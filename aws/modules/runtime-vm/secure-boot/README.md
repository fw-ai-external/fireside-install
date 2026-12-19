# Amazon Linux 2023 UEFI variable store

`al2023-uefi.vars` is `/usr/share/amazon-linux-sb-keys/uefi.vars` from AL2023's
`amazon-linux-sb-keys` package. It is the UEFI variable store, base64 in the
form EC2's `RegisterImage --uefi-data` takes, that enrolls Amazon Linux's Secure
Boot keys (PK, KEK, db). `boot_image.tf` registers the instance's AMI with it,
which turns Secure Boot on. See AWS's
[UEFI Secure Boot on AL2023](https://docs.aws.amazon.com/linux/al2023/ug/uefi-secure-boot.html).

| | |
| --- | --- |
| Package | `amazon-linux-sb-keys-2023.1-1.amzn2023.0.6.noarch` |
| Taken from | `amazonlinux:2023`, release 2023.12.20261120, on 2026-11-23 |
| SHA-256 | `9806a509f8f276367dfc194e47e31b0778363aa74b47a42af942170dcae87450` |

AWS advises using the store from the same AL2023 release as the image, so
that its keys and revocations are current. To refresh it:

```bash
./refresh.sh
```

Then update the table above and check the diff: a changed PK or KEK means
Amazon Linux rotated its keys.
