# Contributing

You do not need to write code to help. A good story from a bad maintenance window is just as useful.

## Ways to help

- **Share an idea for a check.** What broke after a reboot, and how did you find it? [Tell me here](https://github.com/stathislag/patching-validation-toolkit/issues/new?template=new_check.yml).
- **Report a problem.** [Use this form](https://github.com/stathislag/patching-validation-toolkit/issues/new?template=bug_report.yml).
- **Try it on your system** and say if it worked, above all on SLES and RHEL.
- **Pick a small task** with the label [`good first issue`](https://github.com/stathislag/patching-validation-toolkit/labels/good%20first%20issue).

Issues and pull requests are public. Remove server names, IP addresses, user names and company names first.

## Changing a script

1. Fork the repository and make a branch.
2. Make one change at a time.
3. Open a pull request and say what you changed and how you tested it.

GitHub then runs the tests on Windows Server and Linux. You can run the style checks yourself first:

```bash
shellcheck scripts/*.sh tests/*.sh
```

```powershell
Invoke-ScriptAnalyzer -Path ./scripts -Recurse -ExcludeRule PSAvoidUsingWriteHost
```

## Rules for the scripts

- They only check. They never install, restart or change anything, except saving the baseline and the report.
- They stay at operating system level. Checks inside databases or applications belong somewhere else.
- They need nothing extra installed on the server.
- When a check cannot run, it shows `WARN`, never `PASS`.
- Every line looks like this: `[PASS] Name : details`.

By contributing, you agree that your work is shared under the [MIT license](LICENSE).
