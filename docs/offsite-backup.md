# Off-site backups

The nightly backup stays on the same disk as the data. `make k8s-backup-export` copies every backup that is
not there yet to the OneDrive folder, encrypted for one OpenPGP key. Run it after a backup; nothing starts it.

Only the public key stays on the workstation. **Without the private key and its passphrase, the copies cannot
be read by anyone.** Keep the private key in two places outside this machine, and the passphrase in a password
manager, never next to the key: whoever has both can read every copy. If the password manager also holds the
key, the second copy of the passphrase goes somewhere else than the second copy of the key.

## Create the key (once)

Use your own terminal. The private key only ever exists in memory (`/dev/shm`).

```
mkdir -m 700 -p ~/.config/fraud-backup
export GNUPGHOME=$(mktemp -d /dev/shm/fraud-key.XXXXXX) GPG_TTY=$(tty)
gpg --quick-generate-key fraud-backup default default never
gpg --armor --export fraud-backup > ~/.config/fraud-backup/public.asc
gpg --armor --export-secret-keys fraud-backup > "$GNUPGHOME/private.asc"
cp "$GNUPGHOME"/openpgp-revocs.d/*.rev "$GNUPGHOME/revocation.rev"
gpg --with-colons --list-keys fraud-backup | awk -F: '$1=="fpr" {print $10; exit}'
```

The last line prints the fingerprint. It is public: put it, alone, in `k8s/backup/export-key.fpr` with a pull
request. The export refuses a key that has another fingerprint, or any key while this file does not exist.

`revocation.rev` declares the key unusable if it is lost or stolen. gpg made it with the key, in the folder
removed below. It cannot decrypt anything, but it has no passphrase: keep it with the private key.

Save `private.asc` **and** `revocation.rev` outside this machine and compare both with the originals. Only then
remove everything from here:

```
gpgconf --kill all
rm -rf "$GNUPGHOME"
unset GNUPGHOME
```

## Prove that a copy restores

After the first export, then from time to time. It needs Docker, not the cluster or its Secrets.

```
k8s/scripts/backup-export-test.sh <OneDrive>/fraud-backups/<stamp>.tar.gpg <private key file>
```

## What it does not cover

- **The upload.** The script writes to the synchronised folder and cannot see OneDrive. Paused or full, OneDrive
  keeps the files on the local disk only: check the newest one on the web site.
- **Cleaning.** Nothing is deleted. At about 2.5 MB a backup, one a day makes about 1 GB a year.
- **Secrets, RabbitMQ messages.** They are in no backup. The restore test uses new random passwords, which shows
  that the data does not depend on the old ones; rebuilding a whole cluster on a new machine is not tested.
