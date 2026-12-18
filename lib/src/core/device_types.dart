/// Xiaomi Lyra / HyperConnect device type codes.
const int xiaomiDeviceTypePhone = 1;
const int xiaomiDeviceTypePad = 2;
const int xiaomiDeviceTypeWindowsPc = 4;
const int xiaomiDeviceTypeMac = 14;

/// Device type used when enrolling a desktop certificate. Xiaomi has no
/// dedicated Linux icon/type; 4 is the standard Windows PC type, which makes
/// phones render a computer icon instead of the MacBook icon of type 14.
const int xiaomiDeviceTypePc = xiaomiDeviceTypeWindowsPc;
