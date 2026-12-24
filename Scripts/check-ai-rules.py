"""Read-only checks for Wayline instructions, Skill metadata and local Markdown links."""
import re
import sys
from functools import lru_cache
from pathlib import Path
from urllib.parse import unquote

try:
    import yaml
except ImportError:
    sys.exit("规则校验需要 PyYAML，请参阅 docs/development.md 的规则校验章节。")

ROOT = Path(__file__).resolve().parents[1]
SKILLS = ROOT / ".agents/skills"
ENTRY = ROOT / "AGENTS.md"


class UniqueLoader(yaml.SafeLoader):
    def construct_mapping(self, node, deep=False):
        result = super().construct_mapping(node, deep)
        if len(result) != len(node.value):
            raise yaml.YAMLError("duplicate key")
        return result


def fields(text, keys, section=None):
    data = yaml.load(text, Loader=UniqueLoader)
    if section and isinstance(data, dict):
        data = data.get(section)
    if not isinstance(data, dict) or any(
        not isinstance(data.get(k), str) or not data[k].strip() for k in keys
    ):
        raise ValueError
    return data


def check_skill(folder, entry):
    name = folder.name
    path = folder / "SKILL.md"
    if not path.is_file():
        yield path, "缺少 Skill 入口"
        return
    if not re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", name) or len(name) > 64:
        yield path, "Skill 目录名不合法"
    if f"(.agents/skills/{name}/SKILL.md)" not in entry:
        yield ENTRY, f"缺少 {name} 的入口链接"
    try:
        start, header, body = re.split(r"(?m)^---[ \t]*$", path.read_text(encoding="utf-8"), maxsplit=2)
        meta = fields(header, ("name", "description"))
        if start or meta["name"] != name or not body.strip():
            yield path, "检查声明、目录名与正文"
    except (ValueError, yaml.YAMLError):
        yield path, "检查 YAML、name 和 description"
    config = folder / "agents/openai.yaml"
    try:
        ui = fields(config.read_text(encoding="utf-8"),
                    ("display_name", "short_description", "default_prompt"), "interface")
        if re.findall(r"\$([a-z0-9-]+)", ui["default_prompt"]) != [name]:
            yield config, "默认提示词应引用当前 Skill"
    except (OSError, ValueError, yaml.YAMLError):
        yield config, "检查配置文件及 interface 字段"


@lru_cache(None)
def prose(path):
    text = path.read_text(encoding="utf-8")
    # Keep line numbers stable when removing fenced examples.
    text = re.sub(r"(?ms)^ {0,3}(```+|~~~+)[^\n]*\n.*?^ {0,3}\1[ \t]*$",
                  lambda m: "\n" * m[0].count("\n"), text)
    return text


@lru_cache(None)
def anchors(path):
    ids = set()
    for title in re.findall(r"^#{1,6}[ \t]+(.+)$", prose(path), re.M):
        title = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", title)
        base = re.sub(r"[^\w -]", "", title.lower()).replace(" ", "-")
        slug = base
        index = 0
        while slug in ids:
            index += 1
            slug = f"{base}-{index}"
        ids.add(slug)
    return ids


def check_links(path):
    for number, line in enumerate(prose(path).splitlines(), 1):
        line = re.sub(r"`[^`]*`", "", line)
        for link in re.findall(r"\[[^\]]*\]\(([^)\s]+)\)", line):
            if re.match(r"[a-zA-Z][\w+.-]*:|//", link):
                continue
            ref, _, anchor = link.partition("#")
            target = (path.parent / unquote(ref)).resolve() if ref else path
            if not target.is_relative_to(ROOT) or not target.exists():
                yield path, f"{number} 本地链接缺失或越出仓库"
            elif anchor and target.suffix == ".md" and (not target.is_file() or unquote(anchor) not in anchors(target)):
                yield path, f"{number} 章节锚点不存在"


def main():
    errors = []
    if not ENTRY.is_file() or not SKILLS.is_dir():
        sys.exit("缺少 AGENTS.md 或 .agents/skills")
    folders = sorted(p for p in SKILLS.iterdir() if p.is_dir())
    if not folders:
        sys.exit("缺少项目 Skill")
    for folder in folders:
        errors.extend(check_skill(folder, prose(ENTRY)))
    pages = [ENTRY, *sorted(SKILLS.rglob("*.md")), *sorted((ROOT / "docs").rglob("*.md"))]
    for path in pages:
        errors.extend(check_links(path))
    for path, message in errors:
        print(f"{path.relative_to(ROOT)}: {message}", file=sys.stderr)
    if errors:
        return 1
    print(f"规则校验通过，检查了 {len(folders)} 个 Skill 和 {len(pages)} 份 Markdown。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
