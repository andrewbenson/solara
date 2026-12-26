import sys
from pathlib import Path

sys.path[:0] = [sys.argv[1], str(Path(sys.argv[1]) / "components/safe_browsing/content/common/file_type_policies/proto")]
from download_file_types_pb2 import DownloadFileType, DownloadFileTypeConfig


def policy(entry):
    settings, = entry.platform_settings
    return {DownloadFileType.NOT_DANGEROUS: "allow",
            DownloadFileType.ALLOW_ON_USER_GESTURE: "gesture"}.get(settings.danger_level, "hold")


config = DownloadFileTypeConfig.FromString(Path(sys.argv[2]).read_bytes())
if not config.file_types:
    raise ValueError("Missing download file types")
default = policy(config.default_file_type)
with Path(sys.argv[3]).open("w") as output:
    print("#pragma once", file=output)
    print("#include <string_view>", file=output)
    print("namespace solara {", file=output)
    print("inline const char* DownloadPolicy(std::string_view extension) {", file=output)
    for entry in config.file_types:
        level = policy(entry)
        if level != default:
            print(f'  if (extension == "{entry.extension}") return "{level}";', file=output)
    print(f'  return "{default}";', file=output)
    print("}\n}", file=output)
