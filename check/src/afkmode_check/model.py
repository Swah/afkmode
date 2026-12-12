"""Finding schema and error type shared by the runner and providers."""
from __future__ import annotations

from dataclasses import asdict, dataclass

SCHEMA = "afkmode.findings/1"
INPUT_SCHEMA = "afkmode.check-input/1"
SEVERITIES = ("error", "warning")


class CheckError(Exception):
    """A setup, baseline, launch or provider failure (exit code 2). ``kind`` names the stage."""

    def __init__(self, kind: str, message: str):
        super().__init__(message)
        self.kind = kind


@dataclass(frozen=True, order=True)
class Finding:
    path: str
    line: int
    rule: str
    severity: str
    subject: str
    message: str
    fix: str = ""

    def key(self, path: str | None = None) -> tuple[str, str, str]:
        """The identity used to match a finding against the baseline: path, rule and subject."""
        return (self.path if path is None else path, self.rule, self.subject)

    def to_dict(self) -> dict:
        return asdict(self)

    @classmethod
    def from_dict(cls, value: object) -> "Finding":
        if not isinstance(value, dict):
            raise CheckError("provider", f"finding is not an object: {value!r}")
        try:
            severity = "warning" if value.get("severity") == "advisory" else value.get("severity", "error")
            if severity not in SEVERITIES:
                raise ValueError(f"severity {severity!r}")
            return cls(path=str(value["path"]), line=int(value.get("line") or 1), rule=str(value["rule"]),
                       severity=severity, subject=str(value.get("subject", "")),
                       message=str(value.get("message", "")), fix=str(value.get("fix", "")))
        except (KeyError, TypeError, ValueError) as exc:
            raise CheckError("provider", f"invalid finding {value!r}: {exc}") from exc


def blocking(findings) -> list[Finding]:
    return [f for f in findings if f.severity == "error"]


def error_report(error: BaseException, check: str = "all") -> dict:
    return {"schema": SCHEMA, "check": check, "status": "error",
            "kind": getattr(error, "kind", "setup"), "message": str(error), "findings": []}
