# Sentinel Ops Installer

Installs and runs Sentinel Ops on a Linux server: self-hosted **Supabase**,
**Logflare** and the **Sentinel Ops frontend**, all in Docker. One command
turns a clean server and a deploy key into a working installation; the same
`sentinel-ops` command then handles updates, backups, restores, rollbacks,
hardening and disk hygiene.

## Documentation

**All documentation is in the [wiki](https://github.com/BrainStation-23/ComplianceOS-installer/wiki)**,
written as a playbook:

- [Before you install](https://github.com/BrainStation-23/ComplianceOS-installer/wiki/Before-You-Install) and [Install](https://github.com/BrainStation-23/ComplianceOS-installer/wiki/Install)
- [Go live on a domain](https://github.com/BrainStation-23/ComplianceOS-installer/wiki/Go-Live-on-a-Domain)
- [Deploy a release](https://github.com/BrainStation-23/ComplianceOS-installer/wiki/Deploy-a-Release), [Backup and restore](https://github.com/BrainStation-23/ComplianceOS-installer/wiki/Backup-and-Restore), [Troubleshooting](https://github.com/BrainStation-23/ComplianceOS-installer/wiki/Troubleshooting)
- [Command reference](https://github.com/BrainStation-23/ComplianceOS-installer/wiki/Command-Reference)

On a server, `sentinel-ops --help` lists every command.

## Demo servers

A demo or QA server can be filled with the application's demo data: fake
people, devices, alerts and history, with no agents enrolled.

```bash
sudo sentinel-ops seed demo                      # 25 devices
sudo sentinel-ops seed demo --devices 500 --admin-email you@example.com
curl -fsSL .../install.sh | sudo bash -s -- --with-demo-data   # a fresh install, seeded
```

- It only ever runs when asked. `install`, `update`, `auto-update` and
  `repair` never seed.
- It refuses unless every migration is applied, and the database refuses (and
  changes nothing) once any real user or agent exists.
- `seed demo` asks you to type the server's hostname. `--yes` skips that only
  when there is no terminal.
- It prints a random password once, for `admin@sentinel.local` (or
  `--admin-email`), `operator@sentinel.local` and `viewer@sentinel.local`. The
  password is not stored anywhere.
- The seeded devices are fake and can't authenticate as agents.
- Seeded data can't be removed. To get a clean server, rebuild it.
  `sentinel-ops status` shows that a server holds demo data.

The seed itself (`supabase/seeds/demo/`) belongs to the application repository.

## Contributing

```bash
./tests/run.sh
```

Pull requests go to `main`. A change that alters behaviour updates the wiki too;
see [Contributing](https://github.com/BrainStation-23/ComplianceOS-installer/wiki/Contributing).
