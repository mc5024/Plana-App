/// M3 Expressive 形状:圆角多边形、预置形状目录、形状间的变形。
///
/// 移植自 Flutter 官方 `material_ui` 1.11.1 的 `MaterialShapes` /
/// `MaterialShapeBorder` / `RoundedPolygon`(BSD-3,见 THIRD_PARTY_NOTICES)。
/// 本项目还在用 `package:flutter/material.dart`,整包迁到 material_ui 牵动太大,
/// 只把这套与主题无关、只依赖 painting 的几何部分搬过来。
library;

export 'material_shape_border.dart' show MaterialShapeBorder;
export 'material_shapes.dart' show MaterialShapes;
export 'src/corner_rounding.dart' show CornerRounding;
export 'src/cubic.dart' show CubicBezier, pathFromCubics;
export 'src/morph.dart' show Morph;
export 'src/rounded_polygon.dart' show RoundedPolygon, RoundedPolygonInternals;
