import '../../../core/app_info.dart';
import '../../../core/server/server_models.dart';

DeviceInfo describeThisDevice(String deviceId) => DeviceInfo(
  deviceId: deviceId,
  name: 'Skylar Web',
  platform: 'web',
  os: 'web',
  appVersion: appVersion,
);
