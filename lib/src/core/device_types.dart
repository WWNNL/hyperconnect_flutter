/// Xiaomi Lyra / HyperConnect device type codes recognized by phones.
const int xiaomiDeviceTypePhone = 1;
const int xiaomiDeviceTypePad = 2;
const int xiaomiDeviceTypeWindowsPc = 4;
const int xiaomiDeviceTypeMac = 14;

/// All selectable desktop identity types exposed in the UI. Other numeric
/// values (such as 3 or 5) are not recognized by HyperOS peers and must not
/// be advertised.
const List<int> supportedXiaomiDeviceTypes = [
  xiaomiDeviceTypePhone,
  xiaomiDeviceTypePad,
  xiaomiDeviceTypeWindowsPc,
  xiaomiDeviceTypeMac,
];

/// Device type used by default when enrolling a desktop certificate. Xiaomi
/// has no dedicated Linux icon/type; 4 is the standard Windows PC type.
const int xiaomiDeviceTypePc = xiaomiDeviceTypeWindowsPc;
