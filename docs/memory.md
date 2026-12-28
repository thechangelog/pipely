# Memory

Each machine has to fit all of this in RAM:

| What | Size |
|---|---|
| Varnish memory cache | `VARNISH_SIZE`, plus about 25% overhead |
| Tracking the 180GB disk cache (page tables) | up to about 370MB |
| Vector, varnishncsa & the shared log | about 200MB |
| tls-exterminator (4 processes) | about 40MB, more when busy |
| Kernel | about 100MB |

`VARNISH_SIZE` used to be 70% of RAM, which does not fit. Linux then killed
Varnish, and both caches were lost: 12 times in 49 days on `dfw` (measured
2026-12-28). Limits are now set per machine size, in MB, in the instance's
`.envrc`, and `just deploy` refuses anything above half of RAM.

tls-exterminator also needs a limit: the HTTP/2 receive window in `proxy/` is
256KiB per response.

To check a machine: `dmesg | grep 'Killed process'`, and `MGT.child_died` in
`varnishstat -1`.
