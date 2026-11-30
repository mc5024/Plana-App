import 'dart:math' as math;

/// 滑块式分段 / 胶囊页签的「液态」拉伸系数:位置 [pos](页签动画值,可以落在
/// 两格之间)正好在格上时为 0,走到两格正中时为 1,按正弦过渡。
///
/// 调用方乘上想要的最大增量加到滑块宽度上、左边再让出一半 —— 滑块移动途中
/// 略微拉长、到位缩回,跟手翻页时也一样(M3 Expressive 指示器的手感)。
/// 「减弱动态效果」时调用方传 0 倍即可。
double thumbStretch(double pos) =>
    math.sin(math.pi * (pos - pos.floorToDouble()));
