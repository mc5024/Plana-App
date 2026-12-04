#!/usr/bin/env python3
"""把 ios/Runner/ 下的一个文件加进 Runner target 的资源(Copy Bundle Resources)。

prepare_ios.sh 用它把 PrivacyInfo.xcprivacy 和 Liquid Glass 图标 AppIcon.icon 挂进
Flutter 现生成的 Xcode 工程。.icon 是个文件夹(Icon Composer 的文档包),和 Xcode 里
直接拖进去一样登记成 folder.iconcomposer.icon,由 actool 编进 Assets.car。
不依赖 xcodeproj gem(Homebrew 装的 CocoaPods 自带一套 Ruby,系统 Ruby 里常常没有),
只按 Flutter 模板的结构做文本插入:

  - PBXFileReference:新文件的引用
  - PBXBuildFile:这个引用在资源阶段里的那一项
  - Runner 组的 children、Runner target 的 PBXResourcesBuildPhase 的 files

已经加过就什么都不做(可重复运行)。找不到模板里该有的段落时报错退出,
不硬改 —— 改坏 pbxproj 比缺一个文件难查得多。

用法:pbx_add_resource.py <project.pbxproj> <文件名>
"""

import hashlib
import re
import sys


# 按扩展名定 lastKnownFileType;其余一律当普通文件
_FILE_TYPES = {
    ".xcprivacy": "text.xml",
    ".icon": "folder.iconcomposer.icon",
}


def _file_type(name: str) -> str:
    for ext, kind in _FILE_TYPES.items():
        if name.endswith(ext):
            return kind
    return "file"


def _id(seed: str) -> str:
    """稳定的 24 位十六进制 ID:同一文件名每次生成同一个,重跑不会长出重复项。"""
    return hashlib.sha1(seed.encode()).hexdigest()[:24].upper()


def _block(text: str, header: str) -> tuple[int, int]:
    """`header = {` 开头那一段对象的 (起, 止) 下标(止在匹配的 `};` 之后)。"""
    start = text.find(header)
    if start < 0:
        raise SystemExit(f"pbxproj 里找不到:{header}")
    depth = 0
    i = text.index("{", start)
    while i < len(text):
        c = text[i]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return start, text.index(";", i) + 1
        i += 1
    raise SystemExit(f"pbxproj 结构不完整:{header}")


def _insert_into_list(text: str, header: str, key: str, line: str) -> str:
    """在 `header` 那个对象的 `key = (` 列表末尾插一行。"""
    start, end = _block(text, header)
    obj = text[start:end]
    m = re.search(rf"\n(\s*){key} = \(\n", obj)
    if not m:
        raise SystemExit(f"{header} 里没有 {key}")
    close = obj.index(");", m.end())
    at = obj.rindex("\n", 0, close) + 1  # 收尾那行 `);` 的行首
    obj = obj[:at] + f"{m.group(1)}\t{line}\n" + obj[at:]
    return text[:start] + obj + text[end:]


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    path, name = sys.argv[1], sys.argv[2]
    text = open(path, encoding="utf-8").read()
    if f"/* {name} */" in text:
        return

    ref_id = _id(f"plana-ref-{name}")
    build_id = _id(f"plana-build-{name}")

    # Runner target 的资源阶段:从 Runner 那个 PBXNativeTarget 的 buildPhases 里找
    tstart, tend = _block(text, "/* Runner */ = {\n\t\t\tisa = PBXNativeTarget;")
    phases = re.findall(r"([0-9A-F]{24}) /\* Resources \*/", text[tstart:tend])
    if len(phases) != 1:
        raise SystemExit("找不到 Runner target 的 Resources 阶段")
    resources = phases[0]

    text = text.replace(
        "/* Begin PBXBuildFile section */\n",
        "/* Begin PBXBuildFile section */\n"
        f"\t\t{build_id} /* {name} in Resources */ = "
        f"{{isa = PBXBuildFile; fileRef = {ref_id} /* {name} */; }};\n",
        1,
    )
    text = text.replace(
        "/* Begin PBXFileReference section */\n",
        "/* Begin PBXFileReference section */\n"
        f"\t\t{ref_id} /* {name} */ = {{isa = PBXFileReference; "
        f"lastKnownFileType = {_file_type(name)}; path = {name}; "
        f'sourceTree = "<group>"; }};\n',
        1,
    )
    text = _insert_into_list(
        text,
        "/* Runner */ = {\n\t\t\tisa = PBXGroup;",
        "children",
        f"{ref_id} /* {name} */,",
    )
    text = _insert_into_list(
        text,
        f"{resources} /* Resources */ = {{",
        "files",
        f"{build_id} /* {name} in Resources */,",
    )
    open(path, "w", encoding="utf-8").write(text)


if __name__ == "__main__":
    main()
