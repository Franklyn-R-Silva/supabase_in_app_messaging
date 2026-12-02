# Security Policy

## Supported Versions

Security fixes go to the latest release. Please upgrade before reporting.

| Version | Supported |
|---------|-----------|
| Latest release | ✅ |
| Older releases | ❌ |

## What is sensitive here

`supabase_in_app_messaging` shows campaigns chosen on the server for each user. A flaw that exposes campaigns or audience lists meant for other users, lets a client create or change campaigns, or lets one user read or forge another user's impressions, is a vulnerability. So is anything in how this repository builds and publishes the package.

## Reporting a Vulnerability

**Preferred:** GitHub's
[private vulnerability reporting](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/security/advisories/new)
("Report a vulnerability" under the Security tab).

**Or** email the maintainer at franklyn.dev.mobile@gmail.com. Either way, include:

- A description of the vulnerability and its impact
- Steps to reproduce (a minimal sample is ideal)
- The `supabase_in_app_messaging`, Flutter and Supabase versions affected

Please do not open a public issue for a vulnerability.

## Response Expectations

- **Acknowledgement:** within 5 business days
- **Assessment & fix timeline:** communicated after triage
- **Disclosure:** coordinated. Reporters are credited unless they prefer to
  stay anonymous.
