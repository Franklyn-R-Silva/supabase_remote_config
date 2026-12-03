# Security Policy

## Supported Versions

Security fixes go to the latest release. Please upgrade before reporting.

| Version | Supported |
|---------|-----------|
| Latest release | ✅ |
| Older releases | ❌ |

## What is sensitive here

`supabase_remote_config` resolves values on the server so targeting rules never reach the device. A flaw that exposes the rules or values meant for other users, lets a client write configuration, or makes a client get values whose conditions it does not meet, is a vulnerability. So is anything in how this repository builds and publishes the package.

## Reporting a Vulnerability

**Preferred:** GitHub's
[private vulnerability reporting](https://github.com/Franklyn-R-Silva/supabase_remote_config/security/advisories/new)
("Report a vulnerability" under the Security tab).

**Or** email the maintainer at franklyn.dev.mobile@gmail.com. Either way, include:

- A description of the vulnerability and its impact
- Steps to reproduce (a minimal sample is ideal)
- The `supabase_remote_config`, Flutter and Supabase versions affected

Please do not open a public issue for a vulnerability.

## Response Expectations

- **Acknowledgement:** within 5 business days
- **Assessment & fix timeline:** communicated after triage
- **Disclosure:** coordinated. Reporters are credited unless they prefer to
  stay anonymous.
