/// Xiaomi Lyra / HyperConnect device type codes.
const int xiaomiDeviceTypePhone = 1;
const int xiaomiDeviceTypePad = 2;
const int xiaomiDeviceTypePadLarge = 3;
const int xiaomiDeviceTypeWindowsPc = 4;
const int xiaomiDeviceTypeComputer = 5;
const int xiaomiDeviceTypeMac = 14;

/// All selectable desktop identity types exposed in the UI.
const List<int> supportedXiaomiDeviceTypes = [
  xiaomiDeviceTypePhone,
  xiaomiDeviceTypePad,
  xiaomiDeviceTypePadLarge,
  xiaomiDeviceTypeWindowsPc,
  xiaomiDeviceTypeComputer,
  xiaomiDeviceTypeMac,
];

/// Device type used by default when enrolling a desktop certificate. Xiaomi
/// has no dedicated Linux icon/type; 4 is the standard Windows PC type.
const int xiaomiDeviceTypePc = xiaomiDeviceTypeWindowsPc;
