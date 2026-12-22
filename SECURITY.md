# Security policy

## Supported versions

Saci is in its 0.x series. Security fixes go into the latest minor
release, and into the previous one when the fix applies cleanly.

| Version | Supported |
|---|---|
| 0.14.x | Yes |
| 0.13.x | Security fixes only |
| < 0.13 | No |

## Reporting a vulnerability

Please do not report vulnerabilities in public issues, pull requests or
discussions.

Report them privately through GitHub: open the repository's **Security**
tab and choose **Report a vulnerability**. Include:

- the affected version or commit;
- a description of the issue and its impact;
- steps or a minimal app to reproduce it;
- any fix or mitigation you have in mind.

You should get an acknowledgement within a few days. Once the issue is
confirmed, a fix is prepared in a private fork, released, and announced
in the [changelog](CHANGELOG.md) and a GitHub security advisory that
credits you, unless you prefer to stay anonymous.

## Scope

In scope: the framework code in this repository, the `saci` CLI, and the
files `saci new` and the generators write into applications (Dockerfile,
deploy configuration, security defaults).

Out of scope: vulnerabilities in Crystal itself, in the database
drivers, or in an application's own code, unless Saci makes them
exploitable through an unsafe default.
