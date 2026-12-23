Product fixes that are not merged yet, one `*.patch` file each, made for `git apply` from the root of the repository.

There are none at present, so `hostman-build.sh` builds the product source as it is. When a patch file is here, the script
applies it to a copy of the product package, so that a run does not find the same crash again; `FUZZ_STRICT=1` or
`FUZZ_APPLY_KNOWN_FIXES=0` builds the unpatched source. See ../README.md, "Known findings".
