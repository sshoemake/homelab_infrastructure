# Infrastructure Notifications

Centralized email notification utility for homelab infrastructure.

Notifications are sent through Gmail SMTP using msmtp.

## Components

- `notify.sh`: Shared notification utility.
- `msmtp/config.example`: Example Gmail SMTP configuration.

## SMTP Configuration

### Option A (recommended): canonical config + bootstrap/render

1. Create local canonical config (gitignored):

```bash
cd ~/homelab_infrastructure
cp config/homelab.env.example config/homelab.env
chmod 600 config/homelab.env
```

2. Set notification values in `config/homelab.env` (`NOTIFY_TO`, `SMTP_FROM`, `SMTP_USER`, `SMTP_APP_PASSWORD`, optionally `SMTP_HOST`/`SMTP_PORT`/`MSMTP_ACCOUNT`).

3. Install/configure via bootstrap:

```bash
./scripts/bootstrap.sh --profile notifications
```

This installs `msmtp`/`msmtp-mta`/`ca-certificates`, creates `~/.config/msmtp` with safe permissions, and renders `~/.config/msmtp/config` from canonical config (only when missing).

To render only the msmtp config manually (no package install):

```bash
./scripts/render-homelab-env.sh --only notifications
```

### Option B: manual config

```bash
sudo apt update
sudo apt install -y msmtp msmtp-mta ca-certificates

mkdir -p ~/.config/msmtp
chmod 700 ~/.config/msmtp

cp ~/homelab_infrastructure/notifications/msmtp/config.example ~/.config/msmtp/config
# edit placeholders, then:
chmod 600 ~/.config/msmtp/config
```

Replace:
- `YOUR_GMAIL_ADDRESS@gmail.com` with your Gmail address.
- `YOUR_16_CHARACTER_APP_PASSWORD` with the App Password Google generated.

### Verify

```bash
ls -ld ~/.config/msmtp
ls -l ~/.config/msmtp/config
msmtp --version
printf 'To: YOUR_DESTINATION_EMAIL\nSubject: Odroid SMTP Test\n\nGmail SMTP notification test successful.\n' | msmtp -a gmail YOUR_DESTINATION_EMAIL
tail -20 ~/.config/msmtp/msmtp.log
```

## Runtime configuration

`notify.sh` reads `NOTIFY_TO`, `MSMTP_ACCOUNT`, and `SMTP_PROVIDER` from `config/homelab.env` when that local file exists. Explicit environment variables still take precedence, so ad-hoc overrides work:

```bash
./notifications/notify.sh success "Subject" "Message"
NOTIFY_TO="other@example.com" ./notifications/notify.sh success "Subject" "Message"
```

Use `HOMELAB_CONFIG_FILE=/path/to/env` to point `notify.sh` at an alternate canonical config file.

## Usage

Send a success notification:

    ./notifications/notify.sh success \
        "Backup Completed" \
        "Meal_Project backup completed successfully."

Send a failure notification:

    ./notifications/notify.sh failure \
        "Backup Failed" \
        "Meal_Project backup encountered an error."

Every message is sent as `multipart/alternative`. The plain-text body is always
included, and a styled HTML body is generated automatically from the message:

- status pill colored green for success and red for failure,
- host and timestamp metadata,
- the message in a readable card with line breaks preserved.

To send a fully custom HTML report, pass it as the fourth argument. The plain
message is still used as the text-only fallback:

    ./notifications/notify.sh success \
        "Daily Monitoring Report" \
        "See the HTML report for details." \
        /path/to/report.html

## Logging

Notification activity is logged to:

    ~/.local/state/homelab/notifications.log

SMTP delivery details are logged separately to:

    ~/.config/msmtp/msmtp.log

## Security

- SMTP credentials remain outside the repository.
- Gmail authentication uses an App Password.
- TLS is enabled for SMTP connections.
- Notification logs are restricted to the owner.