# Access portal (internal.qcicloud.com) design

Approved by Babu 2026-12-30.

**Intent.** Employees open network access to a few development servers for their own IP address without anyone editing Azure firewall rules by hand.

**Goals**
- Sign in with Google, `quickcustomintelligence.com` Workspace accounts only.
- List five servers (NewDevelopApp, NewDevelopSQL, NewDevelop2SQL, qcihotfixapp, qcihotfixsql) and four services on each: SQL 1433, RDP 3389, SSH 22, HTTP 80 and 443.
- Add or remove an IP address; the NSG of each chosen server is updated straight away.

**Non-goals.** Server logins, other servers, expiry, an admin view, cleaning up the hand-made rules.

**Must never happen.** The portal changes a rule it did not create; an employee removes someone else's entry; an address range or non-public address is accepted.

**Approaches considered**
1. *NSG rules are the only record* (picked): one rule per employee, IP and server, owner in the description. The page cannot disagree with the firewall.
2. Database plus sync job: more parts, and drift between the two.
3. Azure just-in-time VM access: needs Defender for Servers and an Azure login per employee.

**Design**
- FastAPI app in `src/qci_access`, one process, `127.0.0.1:8010`, Linux user `qci-access`, behind the existing nginx on CustomerChatalyticsServer.
- Rule name `portal-<user>-<hash of email and IP>`, priority 2000-3999, description `portal v1 | <email> | <date>`, source a single public IPv4.
- Adding the same IP to the same server again adds the services to the existing rule.
- Azure access: the VM's system-assigned identity with a custom role (read NSG; read, write, delete security rules) assigned on the five NSGs only. Azure roles cannot filter by rule name, so the app enforces the `portal-` prefix and owner.
- An iptables rule lets only root and `qci-access` reach the metadata address that hands out the identity's tokens.
- Changes are logged to journald, and Azure keeps its own activity log.
