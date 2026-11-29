"""由 pypinyin(MIT)的字音数据生成 `assets/zh_pinyin.tsv`:汉字 → 常用读音(无声调)。

    pip install pypinyin==0.55.0
    python tool/gen_zh_pinyin.py

产物供 `dart run tool/build_tag_index.dart` 编进离线词库索引,补全拿它做拼音 / 首字母
联想(`yf`、`yinfa` → 银发)。TSV 本身不进包,索引里只收词库用得到的那些字。

**只留常用读音**:pypinyin 的单字表把生僻读音也列全了(猫 māo/miáo、耳 ěr/réng、
女 nǚ/rǔ),全收的话 `mr` 也能拼出「猫耳」。所以按它的词组表数一遍:每个字在词组里
各读音出现几次,留下占比 ≥8% 且至少 3 次的(长 cháng/zhǎng、重 zhòng/chóng、
着 zhe/zhuó/zháo 都留得住),词组里没怎么出现过的字(总数不到 10 次)补上单字表的
第一个读音。ü 写成 v(lv、nv),与主流输入法一致。
"""

from __future__ import annotations

import collections
import pathlib

import pypinyin
from pypinyin import phrases_dict, pinyin_dict, Style
from pypinyin.style import convert

OUT = pathlib.Path(__file__).resolve().parent.parent / "assets" / "zh_pinyin.tsv"

# CJK 统一表意文字基本区 + 扩展 A(都在 BMP,索引里按 u16 存)
RANGES = [(0x3400, 0x4DBF), (0x4E00, 0x9FFF)]

MIN_SHARE = 0.08
MIN_COUNT = 3
FEW_PHRASES = 10


def plain(p: str) -> str:
    return convert(p, Style.NORMAL, strict=True).replace("ü", "v")


def main() -> None:
    counts: dict[str, collections.Counter] = collections.defaultdict(collections.Counter)
    for phrase, readings in phrases_dict.phrases_dict.items():
        if len(phrase) != len(readings):
            continue
        for ch, r in zip(phrase, readings):
            counts[ch][plain(r[0])] += 1

    lines = []
    for lo, hi in RANGES:
        for cp in range(lo, hi + 1):
            raw = pinyin_dict.pinyin_dict.get(cp)
            if not raw:
                continue
            ch = chr(cp)
            single = [plain(x) for x in raw.split(",")]
            c = counts.get(ch)
            total = sum(c.values()) if c else 0
            keep: list[str] = []
            if c:
                for r, n in c.most_common():
                    if not keep or (n >= MIN_COUNT and n / total >= MIN_SHARE):
                        keep.append(r)
            if total < FEW_PHRASES and single[0] not in keep:
                keep.append(single[0])
            keep = [r for r in dict.fromkeys(keep) if r.isascii() and r.isalpha()]
            if keep:
                lines.append(f"{ch}\t{','.join(keep)}")

    OUT.write_text(
        f"# 由 tool/gen_zh_pinyin.py 生成(pypinyin {pypinyin.__version__},MIT),勿手改\n"
        + "\n".join(lines)
        + "\n",
        encoding="utf-8",
    )
    print(f"{OUT.name}: {len(lines)} 字")


if __name__ == "__main__":
    main()
