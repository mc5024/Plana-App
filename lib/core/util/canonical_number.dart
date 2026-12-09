/// JSON 数值规范化:去掉整数值多余的小数零,不四舍五入也不转字符串。
num canonicalNumber(num value) {
  if (!value.isFinite) {
    throw ArgumentError.value(value, 'value', 'must be finite');
  }
  return value == value.roundToDouble() ? value.toInt() : value;
}
