# Access portal Implementation Plan

> **For agentic workers:** use superpowers:executing-plans. Executed natively in one session.

**Goal:** Employees add and remove their IP address on five Azure NSGs from internal.qcicloud.com.

**Architecture:** FastAPI app whose only store is the NSG rules, called through the ARM REST API with the VM's managed identity. nginx terminates TLS.

**Tech Stack:** Python 3.12, FastAPI, Authlib, httpx, Jinja2 (all already in this repo), systemd, nginx, certbot.

**Spec:** docs/superpowers/specs/2026-12-30-access-portal-design.md

## Global Constraints
- Rule prefix `portal-`, priorities 2000-3999, description `portal v1 | <email> | <date>` (140 characters at most).
- Services: SQL 1433, RDP 3389, SSH 22, HTTP 80 and 443. TCP, inbound.
- The live customer site's nginx files and services are not edited.

## Review Focus
- Same IP added twice: services merge into one rule, no duplicate.
- Priority taken by a hand edit between read and write: pick another and retry.
- One server fails while others succeed: say which.
- Entry already removed elsewhere: removing it is not an error.
- POST from another qcicloud.com site (same-site cookie is sent): refused by the Origin check.

### Task 1: Firewall client
Files: `src/qci_access/firewall.py`, `tests/test_access_firewall.py`
Produces: `SERVERS`, `SERVICES`, `parse_ip(str) -> str`, `Entry`, `Firewall.entries(email)`, `.add(email, server, ip, services)`, `.remove(email, server, rule)`, `FirewallError`.
- [ ] Tests against a fake ARM transport: add, merge, priority choice and conflict, foreign and hand-made rules untouched, idempotent remove, IP validation
- [ ] Implement, tests pass, commit

### Task 2: Web app
Files: `src/qci_access/web.py`, `src/qci_access/templates/`, `tests/test_access_web.py`
Consumes: Task 1. Produces: `create_app(settings, firewall, client_secret, session_secret)`, `main()`.
- [ ] Tests: login needed, domain check, Origin check, add, remove, partial failure, escaping
- [ ] Implement, tests pass, commit

### Task 3: Host and Azure setup
Files: `servers/access-portal/` (role.json, setup.sh, nginx and systemd files, requirements.txt, deploy.sh)
- [ ] `setup.sh` is re-runnable, runs `nginx -t` before reload, and leaves other sites alone
- [ ] Security review of the whole branch
- [ ] Turn on the identity, create the role, assign it on five NSGs
- [ ] Deploy, get the certificate, confirm customer.chatalytics.com still answers
- [ ] Add and remove a test IP on every server and compare hand-made rules before and after
