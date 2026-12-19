## Removed features

### USBGuard (removed in #1226)

`install_usbguard`, `install_usbguard_prompt`, `uninstall_usbguard`, the
Allow/Block prompt (`distro_config/usbguard/`) and the USBGuard docs page were
removed. No install step, removal command or `make` target remains.

Why: the owner was locked out of one of their machines, most likely by
USBGuard. Its failure mode is a computer that rejects its own keyboard and
mouse, and that risk is too high for a toolkit that runs unattended. A
machine that already has it is cleaned up once, by hand, outside this repo.

--8<-- "CHANGELOG.md"
