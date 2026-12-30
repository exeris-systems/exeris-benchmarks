# Environment Configuration

Standard environment templates and configurations for benchmark runs.

## Files

| File | Purpose |
|---|---|
| `perf-box-amd64.env` | Hardware profile: AMD EPYC bare metal |
| `ci-runner.env` | GitHub Actions runner environment |
| `dev-laptop.env` | Developer machine environment |
| `lab-pve-vm-amd64.host-facts.example.json` | Hypervisor-host facts for the `lab-pve-vm-amd64` profile, in the form `scripts/capture-env.sh --host-facts` embeds. Copy it, re-record `recorded_at` and `other_running_guests` for the campaign at hand, and pass the copy. |
| `lab-pve-vm-amd64.three-host-lan-1g.host-facts.example.json` | The same facts for topology `three-host-lan-1g`: one `hypervisor_hosts` entry per role, each with its own kernel. |
| `role-hosts.example.env` | Where the three roles (sut, db, loadgen) run, in the form `scripts/run-entity-read-by-id.sh --roles-file` reads. The one place role addresses are kept; copy it and fill in the hosts. |

See [docs/hardware-profiles.md](../../docs/hardware-profiles.md) for profile semantics.
