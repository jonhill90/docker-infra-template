#!/usr/bin/env python3
"""Keep the configuration surface honest.

Every ${VAR} a compose file or config template references must be documented in
.env.example or secrets.enc.env.example, and every variable those examples
document must actually be used. Drift in either direction means a user either
hits an undocumented variable or configures something with no effect.

This is the check the SPEC calls the most transferable idea from the reference
implementation. It is CI-and-preflight input only and is never mounted into a
container.

Exit 0 when consistent, 1 otherwise.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

# ${VAR}, ${VAR:-default}, ${VAR-default}
VAR_RE = re.compile(r"\$\{([A-Z_][A-Z0-9_]*)(?::?-[^}]*)?\}")
ASSIGN_RE = re.compile(r"^([A-Z_][A-Z0-9_]*)=")

# Set by scripts/_common.sh derive_env(), not by the user. Documented in
# docs/reference/configuration.md rather than .env.example.
DERIVED = {
    "ADMIN_CERT_RESOLVER",
    "ADMIN_ALLOWED_CIDRS_YAML",
    "EDGE_NETWORK",
    "INTERNAL_NETWORK",
}

# Consumed by shell scripts or Ansible rather than by compose substitution.
SCRIPT_ONLY = {
    # scripts/deploy.sh write_htpasswd()
    "TRAEFIK_ADMIN_PASSWORD_HASH",
    # bootstrap/ansible playbook 03-private-network.yml
    "TAILSCALE_AUTH_KEY",
    "BACKUP_RETENTION_DAYS",
    "DEPLOY_USER",
    "HEALTH_ENDPOINTS",
    "OBSERVABILITY_ENABLED",
    "PORTAINER_ENABLED",
    "PRIVATE_ADMIN_ENABLED",
    "PUBLIC_ALLOWED_PORTS",
    "SSH_PORT",
    "TAILSCALE_ENABLED",
    "TAILSCALE_HOSTNAME",
    "TAILSCALE_TAGS",
    "ADMIN_ALLOWED_CIDRS",
    "DATA_ROOT",
}

# Provider credentials are commented out in the example by design — a user
# uncomments only the ones their DNS provider needs.
OPTIONAL_SECRETS = {
    "CF_DNS_API_TOKEN",
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
    "AWS_REGION",
    "DO_AUTH_TOKEN",
}


def documented(path: Path) -> set[str]:
    """Variable names assigned in an example file, including commented ones."""
    names: set[str] = set()
    if not path.exists():
        return names
    for line in path.read_text().splitlines():
        stripped = line.lstrip("# ").strip()
        match = ASSIGN_RE.match(stripped)
        if match:
            names.add(match.group(1))
    return names


def strip_comments(text: str) -> str:
    """Drop whole-line comments.

    File headers explain the templating with literal ${VAR} examples, which are
    documentation rather than references.
    """
    return "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )


def referenced() -> dict[str, set[str]]:
    """Variables used, mapped to the files using them."""
    uses: dict[str, set[str]] = {}
    globs = [
        "compose/*.yml",
        "compose/overlays/*.yml",
        "config/**/*.tmpl",
    ]
    for pattern in globs:
        for path in ROOT.glob(pattern):
            body = strip_comments(path.read_text())
            for name in VAR_RE.findall(body):
                uses.setdefault(name, set()).add(str(path.relative_to(ROOT)))
    return uses


def main() -> int:
    env_documented = documented(ROOT / ".env.example")
    secrets_documented = documented(ROOT / "secrets" / "secrets.enc.env.example")
    all_documented = env_documented | secrets_documented | DERIVED

    uses = referenced()
    problems: list[str] = []

    for name in sorted(uses):
        if name not in all_documented:
            where = ", ".join(sorted(uses[name]))
            problems.append(
                f"{name} is used in {where} but documented nowhere.\n"
                f"    Add it to .env.example (with a comment) or "
                f"secrets/secrets.enc.env.example."
            )

    known = set(uses) | DERIVED | SCRIPT_ONLY | OPTIONAL_SECRETS
    for name in sorted(env_documented | secrets_documented):
        if name not in known:
            problems.append(
                f"{name} is documented in an example file but used nowhere.\n"
                f"    Remove it, or add the code that consumes it."
            )

    if problems:
        print("Configuration surface drift:\n", file=sys.stderr)
        for problem in problems:
            print(f"  - {problem}", file=sys.stderr)
        print(
            f"\n{len(problems)} problem(s). "
            f"Every variable must be both used and documented.",
            file=sys.stderr,
        )
        return 1

    print(
        f"Configuration surface consistent: "
        f"{len(uses)} variable(s) used, all documented."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
