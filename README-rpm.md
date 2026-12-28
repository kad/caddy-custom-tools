# caddy RPM for EL 10

The custom package and how to run sites with it. The site setup relies only on
what the EPEL package and the EL SELinux policy provide, so it also applies to
the stock `caddy` from EPEL. It was checked against EL 10; Fedora not checked.

## Building

`./tools.sh rpm` takes the spec of the [EPEL package](https://src.fedoraproject.org/rpms/caddy)
(branch `epel10`), adds `caddy-custom-plugins.patch` and our vendored modules,
and builds it in an AlmaLinux 10 container. It keeps EPEL's systemd units,
SELinux labels, default config and patches, runs the upstream tests, then installs
the result in a clean container and checks version and modules. Files land in
`rpm-out/`. The default version is the one in the `Dockerfile`, even if the EPEL
spec is at another one.

It needs git, a local Go (as for `bump-obs`) and podman (or `CONTAINER=docker`),
and builds for the architecture of the build host. `EPEL_BRANCH`, `EPEL_REPO` and
`EL_IMAGE` override the spec and build image.

## Installing

On the host:

    dnf install epel-release
    dnf config-manager --save --setopt=epel.excludepkgs='caddy*'
    dnf install ./caddy-VER-100.kad.*.x86_64.rpm

The package is named `caddy` and replaces the stock one. Without the
`excludepkgs` line, a newer EPEL version would replace it on `dnf upgrade` and
drop the modules.

### Publishing through COPR (not set up)

If copying files to hosts gets tedious, [COPR](https://copr.fedorainfracloud.org)
can host a dnf repository. The SRPM already contains the vendored modules, so
COPR needs no network access during the build. Not tried yet:

    dnf install copr-cli        # API token: https://copr.fedorainfracloud.org/api/
    copr-cli create caddy-custom --chroot epel-10-x86_64      # once
    ./tools.sh rpm
    copr-cli build caddy-custom rpm-out/caddy-VER-*.src.rpm   # newest one

and on each host, keeping the `excludepkgs` line above:

    dnf copr enable USER/caddy-custom
    dnf upgrade caddy

## Sites

EPEL's package runs caddy under SELinux as a web server (`httpd_t`), and so does
`php-fpm`. Pick one layout per host.

| | `/srv` (self-contained) | `/var/www` (conventional) |
|---|---|---|
| doc root | `/srv/SITE/www/public` | `/var/www/SITE/public` |
| uploads | `/srv/SITE/www/uploads` | `/var/www/SITE/uploads` |
| logs | `/srv/SITE/www/logs` | `/var/log/caddy/SITE` |
| SELinux rules to add | uploads | uploads, logs |
| SFTP user | chrooted into the site | not chrooted |

The doc root is never `www` or `SITE` itself, or uploads and logs could be
downloaded. Do not put sites under `/home`: the service unit hides it.

Each site has one user. Its home directory is the site, it owns the content, its
group may read the logs, and the site's PHP runs as it. Caddy reaches the content
through group `caddy`. Several people can share a site by adding their keys to
the user's key file.

| Directory | Owner | Mode | SELinux type |
|---|---|---|---|
| doc root | `USER:caddy` | `2750` | `httpd_sys_content_t` |
| uploads | `USER:caddy` | `2770` | `httpd_sys_rw_content_t` |
| logs | `caddy:USER` | `2750` | `httpd_log_t` |

The setgid bit (`2`) makes new files take the directory's group. Everything below
runs as root.

## Host setup (once)

    dnf install policycoreutils-python-utils openssh-server logrotate
    ls -Z /usr/bin/caddy        # expect httpd_exec_t

The package labels its files only if `semanage` was present when it was
installed. If the type differs, `dnf reinstall` caddy.

SELinux rules, for `/srv`:

    semanage fcontext -a -t httpd_sys_rw_content_t '/srv/[^/]+/www/uploads(/.*)?'

The policy already labels `/srv/SITE/www` as web content and `www/logs` as logs.
For `/var/www`:

    semanage fcontext -a -t httpd_sys_rw_content_t '/var/www/[^/]+/uploads(/.*)?'
    semanage fcontext -a -t httpd_log_t '/var/log/caddy(/.*)?'
    install -d -m 0755 /var/log/caddy

SFTP for every member of group `sftp-sites`: key only, no shell, no password, no
forwarding. Keys live in a root-owned directory, so users cannot change them.

    groupadd sftp-sites
    install -d -m 0755 /etc/ssh/authorized_keys

`/etc/ssh/sshd_config.d/50-sftp-sites.conf`, for `/srv`:

    Match Group sftp-sites
    	ChrootDirectory %h
    	ForceCommand internal-sftp -d /www -u 0027
    	AuthorizedKeysFile /etc/ssh/authorized_keys/%u
    	AuthenticationMethods publickey
    	DisableForwarding yes

For `/var/www`, drop `ChrootDirectory` and use:

    	ForceCommand internal-sftp -d %d -u 0027

Then `sshd -t && systemctl reload sshd`. Adding sites later needs no change here.

`/etc/logrotate.d/caddy` (for `/var/www` the path is `/var/log/caddy/*/*.log`):

    /srv/*/www/logs/*.log {
    	daily
    	rotate 14
    	compress
    	missingok
    	notifempty
    	copytruncate
    }

### Admin API

By default caddy's admin API listens on `localhost:2019` without authentication,
so any local process, including a site's PHP, can replace the whole web server
configuration. Move it to a socket that only caddy (and root) can use:

    semanage fcontext -a -t httpd_var_run_t '/run/caddy(/.*)?'
    install -d /etc/systemd/system/caddy.service.d
    printf '[Service]\nRuntimeDirectory=caddy\nRuntimeDirectoryMode=0750\n' \
        >/etc/systemd/system/caddy.service.d/admin.conf

Add this as the first block of `/etc/caddy/Caddyfile`:

    {
    	admin unix//run/caddy/admin.sock
    }

Then `systemctl daemon-reload && systemctl restart caddy`. `systemctl reload`
keeps working.

## Adding a site

Set these first; the commands below and in the PHP section use them.

    site=example.com
    user=example

For `/srv`:

    home=/srv/$site
    base=$home/www
    logs=$base/logs
    install -d -m 0755 $home $base

For `/var/www`:

    home=/var/www/$site
    base=$home
    logs=/var/log/caddy/$site
    install -d -m 0755 $home

Then, for both:

    useradd --no-create-home --home-dir $home --shell /usr/sbin/nologin -G sftp-sites $user
    install -d -o $user -g caddy -m 2750 $base/public
    install -d -o $user -g caddy -m 2770 $base/uploads
    install -d -o caddy -g $user -m 2750 $logs
    restorecon -R $home $logs
    install -m 0644 $user.pub /etc/ssh/authorized_keys/$user

`/etc/caddy/Caddyfile.d/$site.caddyfile`, with the real paths written out:

    example.com {
    	root * /srv/example.com/www/public
    	file_server
    	log {
    		output file /srv/example.com/www/logs/access.log {
    			roll_disabled
    			mode 0640
    		}
    	}
    }

Then `systemctl reload caddy`. To check the configuration by hand, use
`runuser -u caddy -- caddy validate --config /etc/caddy/Caddyfile`: run as root,
it creates log files that caddy then cannot open.

- `roll_disabled`: caddy's own rotation renames files, which SELinux does not
  allow on `httpd_log_t`. logrotate does it instead.
- `mode 0640`: the default `0600` would keep the site user from reading.

The user connects with `sftp example@HOST`, can change `public` and `uploads`,
and can read the logs but not change caddy's. sshd needs no reload.

## PHP

Once per host:

    dnf install php-fpm
    systemctl enable --now php-fpm

`/etc/php.d/99-sites.ini`, so that one site cannot use another's cached scripts:

    opcache.validate_permission=1
    opcache.validate_root=1

For each PHP site, after adding it as above:

    state=/var/lib/php/sites/$site
    install -d -m 0755 /var/lib/php/sites $state
    install -d -o $user -g $user -m 0700 $state/session
    install -d -o $user -g caddy -m 2770 $base/uploads/.tmp
    install -o $user -g $user -m 0640 /dev/null $logs/php-error.log
    restorecon -R $state $base/uploads $logs

`/etc/php-fpm.d/example.com.conf`:

    [example.com]
    user = example
    group = example

    listen = /run/php-fpm/example.com.sock
    listen.owner = caddy
    listen.group = caddy
    listen.mode = 0660

    pm = ondemand
    pm.max_children = 10

    php_admin_value[open_basedir] = /srv/example.com/www/public/:/srv/example.com/www/uploads/:/var/lib/php/sites/example.com/
    php_admin_value[session.save_path] = /var/lib/php/sites/example.com/session
    php_admin_value[upload_tmp_dir] = /srv/example.com/www/uploads/.tmp
    php_admin_value[sys_temp_dir] = /srv/example.com/www/uploads/.tmp
    php_admin_value[error_log] = /srv/example.com/www/logs/php-error.log
    php_admin_flag[log_errors] = on

and add one line to the site's Caddyfile, before `file_server`:

    php_fastcgi unix//run/php-fpm/example.com.sock

Then:

    php-fpm -t && systemctl reload php-fpm caddy

- A new PHP site needs a `php-fpm` reload, but still nothing for sshd.
- `php-error.log` belongs to the site user, since PHP writes it as that user.
  They can change it, so do not treat it as an audit trail.
- PHP runs as the owner of the content, so file permissions alone would let it
  rewrite its own code. SELinux stops that: `httpd_t` cannot write
  `httpd_sys_content_t`. It can write `uploads`.
- Caddy runs PHP only from the doc root. Never serve `uploads` through
  `php_fastcgi`.
- The stock `www` pool (user `apache`) keeps running and is not used here.
- An application that must write elsewhere (cache, generated files) should use
  `uploads`, or you add another `httpd_sys_rw_content_t` rule.

## SFTP notes

- A chroot needs every directory up to and including the home to be owned by
  root and not writable by others, hence root-owned `SITE`.
- Without the chroot (`/var/www`), users can also browse whatever is
  world-readable on the host.
- `-u 0027` keeps new files private to the owner and group `caddy`. A client
  that sets permissions itself (`sftp -p`, `chmod`) can override it; caddy then
  needs group read on files and group read and execute on directories.
- To remove access, delete the key file; `gpasswd -d USER sftp-sites` alone would
  leave the user on the server's default SSH settings.

## Checking

After the first requests and a forced rotation
(`logrotate -f /etc/logrotate.d/caddy`), look for SELinux denials:

    ausearch -m avc -ts recent

The permissions, SFTP, PHP and rotation above were tested in an AlmaLinux 10
container, and so was the admin socket. SELinux enforcement and the systemd units
(including the `RuntimeDirectory` drop-in) were not: the labels come from reading
the EL 10 policy.
