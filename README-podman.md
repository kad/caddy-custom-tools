# caddy in podman on EL 10

`ghcr.io/kad/caddy-custom` as a system (root) podman service on AlmaLinux 10 or
RHEL 10, with PHP in containers too. For caddy installed from the RPM see
[README-rpm.md](README-rpm.md). Do not run both on one host.

Sites are where the RPM's `/srv` layout has them, `/srv/SITE/www`. Everything
else the containers use is under `/srv/web`:

| Path | Content | Owner, mode | SELinux type |
|---|---|---|---|
| `/srv/SITE/www/public` | doc root | `USER:caddy`, `2750` | `httpd_sys_content_t` |
| `/srv/SITE/www/uploads` | writable by PHP, not served | `USER:caddy`, `2770` | `container_file_t` |
| `/srv/SITE/www/logs` | access and PHP error logs | `caddy:USER`, `2750` | `container_file_t` |
| `/srv/web/etc/caddy` | `Caddyfile`, `Caddyfile.d/` | `root`, `0755` | `container_file_t` |
| `/srv/web/etc/php` | one `php-fpm` config per PHP site | `root`, `0755` | `container_file_t` |
| `/srv/web/data`, `config` | caddy's state, certificates and keys | `caddy`, `0750` | `container_file_t` |
| `/srv/web/sock/SITE` | PHP socket | `USER:caddy`, `2750` | `container_file_t` |
| `/srv/web/state/SITE` | PHP sessions | `USER`, `0700` | `container_file_t` |

The policy labels `/srv/SITE/www` as web content by itself, which containers can
read but not write. Do **not** add `:z` or `:Z` to the volumes: it would replace
the labels. `web` cannot be used as a site name.

Only what host services read stays in `/etc`: quadlet units, the sshd block, SSH
keys and the logrotate file. None of it needs a label change.

Each site has one user. Its home directory is the site, it owns the content, its
group may read the logs, and the site's PHP runs as it. Everything below runs as
root.

## Host setup (once)

    dnf install podman policycoreutils-python-utils openssh-server logrotate
    getent group caddy || groupadd --system caddy
    id caddy || useradd --system --no-create-home --gid caddy --shell /usr/sbin/nologin caddy

SELinux:

    semanage fcontext -a -t container_file_t '/srv/web(/.*)?'
    semanage fcontext -a -t container_file_t '/srv/[^/]+/www/uploads(/.*)?'
    semanage fcontext -a -t container_file_t '/srv/[^/]+/www/logs(/.*)?'
    setsebool -P logrotate_read_inside_containers on

Directories:

    install -d -m 0755 /srv/web /srv/web/etc /srv/web/etc/caddy /srv/web/etc/caddy/Caddyfile.d /srv/web/etc/php
    install -d -m 0755 /srv/web/sock /srv/web/state /etc/containers/systemd
    install -d -o caddy -g caddy -m 0750 /srv/web/data /srv/web/config
    restorecon -R /srv/web

The containers use the host network, so the admin API must not stay on
`localhost:2019`, where every local process could reconfigure caddy:

    cat >/srv/web/etc/caddy/Caddyfile <<EOF
    {
    	admin unix//config/admin.sock
    }
    import Caddyfile.d/*.caddyfile
    EOF

The service, as a [quadlet](https://docs.podman.io/en/latest/markdown/podman-systemd.unit.5.html):

    cat >/etc/containers/systemd/caddy.container <<EOF
    [Unit]
    Description=Caddy web server (container)
    After=network-online.target
    Wants=network-online.target

    [Container]
    Image=ghcr.io/kad/caddy-custom:2.11.9
    ContainerName=caddy
    User=$(id -u caddy)
    Group=$(id -g caddy)
    Network=host
    AddCapability=CAP_NET_BIND_SERVICE
    SecurityLabelLevel=s0
    Volume=/srv/web/etc/caddy:/etc/caddy:ro
    Volume=/srv/web/data:/data
    Volume=/srv/web/config:/config
    Volume=/srv:/srv

    [Service]
    ExecReload=/usr/bin/podman exec caddy caddy reload --config /etc/caddy/Caddyfile
    Restart=always

    [Install]
    WantedBy=multi-user.target
    EOF

    systemctl daemon-reload && systemctl start caddy
    firewall-cmd --permanent --add-service=http --add-service=https --add-service=http3
    firewall-cmd --reload

Quadlet services are not `enable`d; the `[Install]` section starts them at boot.

- `SecurityLabelLevel=s0` matters: otherwise files that caddy creates get the
  categories of that one container, and the next one cannot open them.
- `Network=host` keeps real client addresses and needs no published ports.
- To update, change the image tag, `systemctl daemon-reload` and restart.

SFTP for every member of group `sftp-sites`: key only, chrooted into the site, no
shell, no password, no forwarding.

    groupadd sftp-sites
    install -d -m 0755 /etc/ssh/authorized_keys
    cat >/etc/ssh/sshd_config.d/50-sftp-sites.conf <<EOF
    Match Group sftp-sites
    	ChrootDirectory %h
    	ForceCommand internal-sftp -d /www -u 0027
    	AuthorizedKeysFile /etc/ssh/authorized_keys/%u
    	AuthenticationMethods publickey
    	DisableForwarding yes
    EOF
    sshd -t && systemctl reload sshd

Log rotation:

    cat >/etc/logrotate.d/caddy <<EOF
    /srv/*/www/logs/*.log {
    	daily
    	rotate 14
    	compress
    	missingok
    	notifempty
    	copytruncate
    }
    EOF

## Adding a site

    site=example.com
    user=example
    home=/srv/$site
    base=$home/www

    useradd --no-create-home --home-dir $home --shell /usr/sbin/nologin -G sftp-sites $user
    install -d -m 0755 $home $base
    install -d -o $user -g caddy -m 2750 $base/public
    install -d -o $user -g caddy -m 2770 $base/uploads
    install -d -o caddy -g $user -m 2750 $base/logs
    restorecon -R $home
    install -m 0644 $user.pub /etc/ssh/authorized_keys/$user

    cat >/srv/web/etc/caddy/Caddyfile.d/$site.caddyfile <<EOF
    $site {
    	root * $base/public
    	file_server
    	log {
    		output file $base/logs/access.log {
    			roll_disabled
    			mode 0640
    		}
    	}
    }
    EOF

    podman exec caddy caddy validate --config /etc/caddy/Caddyfile
    systemctl reload caddy

No container restart and no sshd change is needed. The user connects with
`sftp example@HOST`, can change `public` and `uploads`, and can read `logs` but
not change caddy's.

- `roll_disabled`: caddy's own rotation is replaced by logrotate.
- `mode 0640`: the default `0600` would keep the site user from reading.

## PHP

Each site gets its own `php-fpm` container. It runs as the site user, sees only
that site, has the code read-only and talks to caddy over a unix socket. With the
variables from "Adding a site" still set:

    sock=/srv/web/sock/$site
    state=/srv/web/state/$site
    install -d -o $user -g caddy -m 2750 $sock
    install -d -o $user -g $user -m 0700 $state
    install -d -o $user -g caddy -m 2770 $base/uploads/.tmp
    install -o $user -g $user -m 0640 /dev/null $base/logs/php-error.log

    cat >/srv/web/etc/php/$site.conf <<EOF
    [global]
    error_log = /proc/self/fd/2
    daemonize = no

    [$site]
    listen = $sock/php.sock
    listen.mode = 0660
    pm = ondemand
    pm.max_children = 10
    php_admin_value[session.save_path] = $state
    php_admin_value[upload_tmp_dir] = $base/uploads/.tmp
    php_admin_value[sys_temp_dir] = $base/uploads/.tmp
    php_admin_value[error_log] = $base/logs/php-error.log
    php_admin_flag[log_errors] = on
    EOF

    cat >/etc/containers/systemd/php-$site.container <<EOF
    [Unit]
    Description=PHP-FPM for $site

    [Container]
    Image=docker.io/library/php:8.3-fpm-alpine
    ContainerName=php-$site
    User=$(id -u $user)
    Group=$(id -g $user)
    SecurityLabelLevel=s0
    Exec=php-fpm --fpm-config /etc/php-site.conf
    Volume=/srv/web/etc/php/$site.conf:/etc/php-site.conf:ro
    Volume=$base/public:$base/public:ro
    Volume=$base/uploads:$base/uploads
    Volume=$base/logs/php-error.log:$base/logs/php-error.log
    Volume=$sock:$sock
    Volume=$state:$state

    [Service]
    Restart=always

    [Install]
    WantedBy=multi-user.target
    EOF

    systemctl daemon-reload && systemctl start php-$site

Add to the site's Caddyfile, before `file_server`, then `systemctl reload caddy`:

    php_fastcgi unix//srv/web/sock/example.com/php.sock

- Content paths are the same inside and outside the containers. Keep it that way:
  caddy tells PHP which file to run by path.
- `php-error.log` belongs to the site user, so do not treat it as an audit trail.
- The official `php` image has few extensions. For `mysqli`, `gd` and others,
  build your own image from it.

## Notes

- A chroot needs every directory up to and including the home to be owned by
  root and not writable by others.
- `-u 0027` keeps new files private to the owner and group `caddy`. A client
  that sets permissions itself (`sftp -p`, `chmod`) can override it.
- To remove access, delete the key file; `gpasswd -d USER sftp-sites` alone would
  leave the user on the server's default SSH settings.

## Checking

After the first requests and a forced rotation
(`logrotate -f /etc/logrotate.d/caddy`), look for SELinux denials:

    ausearch -m avc -ts recent

The commands on this page were run in an AlmaLinux 10 container with two sites,
and the resulting caddy and PHP containers with Docker, using the volumes from
the generated units. Not tested: the units under systemd and podman, SELinux
enforcing, and the `firewall-cmd` lines.
