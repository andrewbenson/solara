from unittest.mock import patch

from solara_cli.commands import TABLE


def legacy_routes(case, *names):
    for name in names:
        gate = patch.dict(TABLE[name], socket=False)
        gate.start()
        case.addCleanup(gate.stop)
