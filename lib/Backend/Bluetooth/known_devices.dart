import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive.dart';
import 'package:logging/logging.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:tail_app/Backend/Bluetooth/bluetooth_message.dart';
import 'package:tail_app/Backend/Device/bluetooth_uart_services_list.dart';
import 'package:tail_app/Backend/utilities/demo_gear_helpers.dart';
import 'package:tail_app/Frontend/pages/actions/actions.dart';

import '../../constants.dart';
import '../Device/common_device_stuffs.dart';
import '../Device/device_definition.dart';
import '../Device/device_registry.dart';
import '../Device/device_type_enum.dart';
import '../Device/stateful/connected_gear.dart';
import '../Device/stored_device.dart';

final Logger _logger = Logger("KnownGear");

class KnownDevices with ChangeNotifier {
  Map<String, StatefulDevice> _state = {};

  Map<String, StatefulDevice> get state => Map.unmodifiable(_state);

  //https://stackoverflow.com/questions/12649573/how-do-you-build-a-singleton-in-dart
  static final KnownDevices instance = KnownDevices._internal();

  KnownDevices._internal() {
    this
      ..removeListener(_onDevicePaired)
      ..addListener(_onDevicePaired);
    reload();
  }

  @visibleForTesting
  Future<void> reload() async {
    final ISentrySpan? span = Sentry.getSpan()?.startChild(
      'KnownDevices.reload',
    );
    Map<String, StatefulDevice> results = {};
    try {
      Box<StoredDevice> box = await Hive.openBox<StoredDevice>(devicesBox);
      Iterable<StoredDevice> storedDevices = box.values;
      if (storedDevices.isNotEmpty) {
        for (StoredDevice e in storedDevices) {
          // We don't care for stored demo gear
          if (e.btMACAddress.contains(demoGearPrefix)) {
            continue;
          }
          DeviceDefinition deviceDefinition = DeviceRegistry.getByUUID(
            e.deviceDefinitionUUID,
          );
          StatefulDevice statefulDevice = StatefulDevice(deviceDefinition, e);
          results[e.btMACAddress] = statefulDevice;
        }
      }
    } catch (e, s) {
      _logger.severe("Unable to load stored devices due to $e", e, s);
      await Hive.deleteBoxFromDisk(devicesBox);
    }
    _state = results;
    //register listeners
    _notify();
    span?.finish();
  }

  /// Register and store the connected/dev gear.
  /// Must be called *BEFORE* setting any values as listeners are not
  /// registered yet
  Future<void> add(StatefulDevice statefulDevice) async {
    final ISentrySpan? span = Sentry.getSpan()?.startChild('KnownDevices.add');
    _state[statefulDevice.storedDevice.btMACAddress] = statefulDevice;
    await store();
    span?.finish();
  }

  Future<void> remove(String id) async {
    final ISentrySpan? span = Sentry.getSpan()?.startChild(
      'KnownDevices.remove',
    );
    _state.remove(id);
    await store();
    span?.finish();
  }

  Future<void> store() async {
    final ISentrySpan? span = Sentry.getSpan()?.startChild(
      'KnownDevices.store',
    );
    _logger.info("Storing gear");
    Box<StoredDevice> box = await Hive.openBox<StoredDevice>(devicesBox);
    await box.clear();
    await box.addAll(state.values.map((e) => e.storedDevice));
    _onDevicePaired();
    _notify();
    span?.finish();
  }

  Future<void> removeDevGear() async {
    _state.removeWhere((ix, device) => isDemoGear(device));
    await store();
  }

  // Helpers for gear connected

  void _notify() {
    notifyListeners();
  }

  /// Returns [StatefulDevice]s that are connected and have a [BluetoothUartService] set. ([StatefulDevice.isReady])
  Iterable<StatefulDevice> get connectedGear {
    return _state.values.where((element) => element.isReady);
  }

  bool get isGlowtipGearConnected {
    return connectedGear
        .map((e) => e.storedDevice.hasGlowtip)
        .any((element) => element == GlowtipStatus.glowtip);
  }

  bool get isLegacyEarsConnected {
    return connectedGear
        .where((p0) => p0.deviceDefinition.deviceType == DeviceType.ears)
        .where((p0) => !p0.bluetoothUartService!.isTailcontrol)
        .isNotEmpty;
  }

  bool get isRgbGearConnected {
    return connectedGear
        .map((e) => e.storedDevice.hasRGB)
        .any((element) => element == RGBStatus.rgb);
  }

  bool get isAllGearConnected {
    return connectedGear.length == state.length;
  }

  Set<DeviceType> get connectedGearTypes {
    return connectedGear.map((e) => e.deviceDefinition.deviceType).toSet();
  }

  bool get hasMultipleTails {
    return KnownDevices.instance.getConnectedGearForType({
          DeviceType.tail,
          DeviceType.miniTail,
        }).length >
        1;
  }

  Iterable<StatefulDevice> getKnownGearForType(Set<DeviceType> deviceTypes) {
    return state.values.where(
      (element) => deviceTypes.contains(element.deviceDefinition.deviceType),
    );
  }

  Iterable<StatefulDevice> getConnectedGearForType(
    Set<DeviceType> deviceTypes,
  ) {
    return connectedGear.where(
      (element) => deviceTypes.contains(element.deviceDefinition.deviceType),
    );
  }

  /// returns connected [StatefulDevice]s that the [StatefulDevice.deviceState] is [DeviceMoveState.standby]
  Iterable<StatefulDevice> get connectedIdleGear {
    return connectedGear.where(
      (element) => element.deviceState.value == DeviceMoveState.standby,
    );
  }

  Iterable<StatefulDevice> getConnectedIdleGearForType(
    Set<DeviceType> deviceTypes,
  ) {
    return connectedIdleGear.where(
      (element) => deviceTypes.contains(element.deviceDefinition.deviceType),
    );
  }

  void _onDevicePaired() {
    for (StatefulDevice statefulDevice in state.values) {
      statefulDevice
        ..removeListener(_notify)
        ..addListener(_notify);

      // Listen for gear color change (Probably should be handled somewhere
      // else)
      statefulDevice.storedDevice
        ..removeListener(_notify)
        ..addListener(_notify);
    }
  }
}

/// Keeps track if any [StatefulDevice] is running a [BluetoothMessage] for the [ActionCard] running indicator
class IsGearMoveRunning extends ChangeNotifier {
  static final IsGearMoveRunning instance = IsGearMoveRunning._internal();

  IsGearMoveRunning._internal() {
    KnownDevices.instance
      ..removeListener(_notify)
      ..addListener(_notify);
    for (StatefulDevice statefulDevice in KnownDevices.instance.state.values) {
      statefulDevice.deviceState
        ..removeListener(_notify)
        ..addListener(_notify);
    }
  }

  bool getState(Set<DeviceType> deviceTypes) {
    return KnownDevices.instance
        .getConnectedGearForType(deviceTypes)
        .where(
          (element) => element.deviceState.value == DeviceMoveState.runAction,
        )
        .isNotEmpty;
  }

  void _notify() {
    notifyListeners();
  }
}
