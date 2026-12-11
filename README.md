# uproot

Free disk space on a [Radicle](https://radicle.xyz) seed node by blocking and
deleting repositories in `$RAD_HOME/storage`.

Selection is filter → sort → limit:

```
--over N / --max-size N      only repos larger than N
--by size|seeds|date         order (default: size, largest first)
--top N | --free-space N     how many to take (default: all that match)
```

Sizes accept IEC suffixes (`500M`, `1.5G`, `2GiB`); a bare number means MiB.
Candidates are shown in a checklist (`[*]` = keep) and nothing is deleted
until you confirm. Each repo is blocked with `rad block` before it is removed,
and deletions are logged to `~/.local/state/uproot/deletions.log`.

## Usage

Run as the seed user, not root. Needs bash 4+, `rad`, `whiptail`, and
coreutils/util-linux (`du`, `numfmt`, `flock`).

```sh
sudo -u seed ./uproot.sh --top 10 --by seeds --over 1G
sudo -u seed ./uproot.sh --free-space 20G --by date
```

`RAD_HOME` (default `/home/seed/.radicle`) and `SEED_USER` (default `seed`)
can be overridden. See `./uproot.sh --help` for all options.

## Tests

The suite runs in a throwaway Debian container, with the repo mounted at
`/work`, against a fake `rad`. It needs root (to drive the script as `seed`),
but keeps all fixtures, logs and wrappers in a fresh temporary directory and
passes `RAD_HOME`, `RAD` and the XDG paths explicitly, so it never touches a
real `~seed/.radicle` or `/usr/bin/rad`. It exits non-zero if any test fails.

```sh
container run --rm -v "$PWD":/work debian:stable bash /work/test/run.sh
podman run --rm -v "$PWD":/work:Z debian:stable bash /work/test/run.sh
```

`test/perf.sh` benchmarks seed counting on a realistic routing table.

## License

ISC, see [LICENSE.txt](LICENSE.txt).
