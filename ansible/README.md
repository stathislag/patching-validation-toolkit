# Check many servers at once with Ansible

These playbooks run the scripts from [`../scripts`](../scripts) on every server in your list and show one summary. They only check. They do not install patches or reboot.

> [!WARNING]
> **Use at your own risk.** The author is not responsible for any damage, downtime or data loss. Provided "as is", without warranty of any kind. See [LICENSE](../LICENSE).
>
> Run it only on servers you are allowed to manage, and test on non-production servers first.

## 1. Install Ansible

Ansible runs on Linux. On a Windows computer, use WSL.

```bash
pipx install --include-deps ansible
pipx inject ansible pywinrm        # only for Windows servers
```

## 2. Make your server list

```bash
cd ansible
cp inventory.example.ini inventory.ini
```

Put your servers in `inventory.ini`. Git ignores this file and the `reports` folder, so your server names stay private. Do not write passwords in it.

## 3. Prepare the servers

**Linux:** you need SSH access with a key, and a user with sudo. Python is not needed on the server.

**Windows:** WinRM must be on, and your user must be a local administrator. WinRM is on by default on Windows Server. To check from an administrator PowerShell:

```powershell
Enable-PSRemoting        # Does nothing if it is already on
```

For domain accounts, use Kerberos: install `pywinrm[kerberos]` and set `ansible_winrm_transport=kerberos` in the inventory.

Test the connection first:

```bash
ansible linux -m ansible.builtin.raw -a uptime
ansible windows -m ansible.windows.win_ping --ask-pass
```

## 4. Run it

Linux and Windows usually have different passwords, so run them one at a time.

| | Linux | Windows |
| :--- | :--- | :--- |
| **Before patching** | `ansible-playbook pre-check.yml --limit linux --ask-become-pass` | `ansible-playbook pre-check.yml --limit windows --ask-pass` |
| **After the reboot** | `ansible-playbook post-check.yml --limit linux --ask-become-pass` | `ansible-playbook post-check.yml --limit windows --ask-pass` |

For one server, use its name: `--limit linux-srv01.example.com`

## 5. Read the result

```text
FAIL  linux-srv01.example.com
      [FAIL] nginx.service : Running before, not running now (see: journalctl -u nginx.service -b)
      [WARN] backup-agent.service : Already failed before patching
PASS  linux-srv02.example.com
ERROR linux-srv03.example.com
      Failed to connect to the host via ssh: Connection refused
```

| Result | Meaning |
| :--- | :--- |
| `PASS` | Nothing to do |
| `WARN` | Read the lines below it |
| `FAIL` | Look at this server first |
| `ERROR` | The check did not run: no connection, wrong password, or no sudo |

The full output of each server is in `reports/pre-check` and `reports/post-check`. The command ends with an error when a server shows `FAIL` or `ERROR`.

The baseline is saved on each server, not on your computer. A second pre-check within 24 hours keeps the first one. To replace it on purpose, add `-e new_baseline=true`.

The next run replaces the reports. Copy them to the change ticket first, if you need to keep them.

## Known issues

| Problem | What to do |
| :--- | :--- |
| `Permission denied (publickey)` | Copy your key: `ssh-copy-id admin@linux-srv01.example.com` |
| `Incorrect sudo password` | Run again with `--ask-become-pass` |
| Windows: `the specified credentials were rejected` | Check the user name format. `user@DOMAIN` needs Kerberos or NTLM, a local account is just `user` |
| Windows: `timed out waiting for ping module test` | The server did not answer for 60 seconds. If it is still starting, wait longer with `-e connect_timeout=300`. If not, port 5985 may be closed. Check the firewall, or ask who manages it |
| WSL ignores `ansible.cfg` | This happens under `/mnt/c`. Clone the repository inside WSL, for example in your home folder |
