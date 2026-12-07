"""Runs one of the tools by name: `python -m photos_share.run photos-dedupe ARGS…`.

The Mac app carries its own Python, where the usual `photos-dedupe` launchers can't be used:
those have the build machine's paths written into them. The names are the
`[project.scripts]` of pyproject.toml, read from the installed package.
"""

from __future__ import annotations

import sys
from importlib.metadata import entry_points


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    tools = {ep.name: ep for ep in entry_points(group="console_scripts")
             if ep.value.startswith("photos_share")}
    if not argv or argv[0] not in tools:
        print(f"usage: python -m photos_share.run {{{','.join(sorted(tools))}}} [args…]",
              file=sys.stderr)
        return 2
    sys.argv = argv              # the tool sees its own name, as when started directly
    result = tools[argv[0]].load()()
    return result if isinstance(result, int) else 0


if __name__ == "__main__":
    sys.exit(main())
