# SayoSign signing core in iAppVM

This directory contains the C signing, CMS, Mach-O, ZIP, X.509, P12 and SRP
kernel from [murk-sus/SayoSign](https://github.com/murk-sus/SayoSign), imported
at tag `1.3.1` (commit `69fb936`).

License: GPL-3.0. See `LICENSE`. iAppVM is distributed under AGPL-3.0; the
combined work remains compatible with both licenses.

Local modifications:

- Added `sayo_sign_options.keep_plugins`, so an app signed with explicit App ID
  provisioning profiles can retain embedded extensions. iAppVM needs this for
  its `LiveProcess.appex`, which has its own profile.
- Added the iAppVM Apple ID provisioning and host-renewal integration around
  the upstream C API.

The unmodified upstream core is available at:
<https://github.com/murk-sus/SayoSign/tree/69fb936/core>.
