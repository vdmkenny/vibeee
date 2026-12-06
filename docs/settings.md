# vibeee settings

<!-- Generated from src/user/proto/schema.zig by `zig build settings-docs`.
     Do not edit: change the schema instead. -->

Every key the system has, what it accepts, and what it is when nobody has
said otherwise. Keys are declared by the system, so a name it does not know
is an error rather than a new setting.

    cfg                       every domain and key
    cfg net                   one domain
    cfg set net.hostname pi   change one
    cfg reset net.hostname    put it back

Values are read from `/etc/<domain>.cfg` first and then from `/cfg` on top,
so an image ships with the first and a machine remembers the second.

## input

| key | accepts | default |
|---|---|---|
| `input.keymap` | be_azerty \| bg \| hr \| cz \| dk \| nl \| gb \| us \| us_intl \| ee \| fi \| fr \| ca \| ch_fr \| de \| at \| ch \| gr \| hu \| is \| ie \| it \| lv \| lt \| no \| pl \| pt \| br \| ro \| ru \| sk \| si \| es \| latam \| se \| tr \| ua | `us_intl` |
| `input.previous` | be_azerty \| bg \| hr \| cz \| dk \| nl \| gb \| us \| us_intl \| ee \| fi \| fr \| ca \| ch_fr \| de \| at \| ch \| gr \| hu \| is \| ie \| it \| lv \| lt \| no \| pl \| pt \| br \| ro \| ru \| sk \| si \| es \| latam \| se \| tr \| ua | `us_intl` |

## log

| key | accepts | default |
|---|---|---|
| `log.console` | a serial port's name, as `ser` lists it | unset |

## wm

| key | accepts | default |
|---|---|---|
| `wm.theme` | slate \| classic \| paper \| dusk | `slate` |
| `wm.bar` | top \| bottom | `top` |
| `wm.wallpaper` | #rrggbb; unset takes the theme's own | unset |
| `wm.scale` | a number | `100` |
| `wm.master` | a number | `58` |
| `wm.accent` | blue \| indigo \| violet \| magenta \| red \| orange \| amber \| green \| teal \| cyan | `blue` |
| `wm.pointer` | white \| black \| red \| green \| blue \| yellow | `white` |
| `wm.setup` | true \| false | `true` |

## net

| key | accepts | default |
|---|---|---|
| `net.hostname` | letters, digits and hyphens; unset takes vibeee-<address> | unset |
| `net.if0_match` | a class (ether, wifi), a driver name, a bus location, or unset | `ether` |
| `net.if0_enabled` | true \| false | `true` |
| `net.if0_default` | true \| false | `false` |
| `net.if0_address` | an address and prefix, a.b.c.d/nn; unset asks DHCP | unset |
| `net.if0_gateway` | an address, a.b.c.d; unset takes what the lease offers | unset |
| `net.if0_dns` | up to two addresses, comma separated | unset |
| `net.if0_ssid` | a network name, up to 32 characters | unset |
| `net.if0_psk` | a passphrase of 8 to 63 characters, or 64 hex digits | unset |
| `net.if0_channel` | a number | `0` |
| `net.if0_regdomain` | conservative \| fcc \| etsi \| mkk \| unrestricted | `conservative` |
| `net.if0_txpower` | regulatory \| max \| a number of dBm | `regulatory` |
| `net.if1_match` | a class (ether, wifi), a driver name, a bus location, or unset | `wifi` |
| `net.if1_enabled` | true \| false | `true` |
| `net.if1_default` | true \| false | `false` |
| `net.if1_address` | an address and prefix, a.b.c.d/nn; unset asks DHCP | unset |
| `net.if1_gateway` | an address, a.b.c.d; unset takes what the lease offers | unset |
| `net.if1_dns` | up to two addresses, comma separated | unset |
| `net.if1_ssid` | a network name, up to 32 characters | unset |
| `net.if1_psk` | a passphrase of 8 to 63 characters, or 64 hex digits | unset |
| `net.if1_channel` | a number | `0` |
| `net.if1_regdomain` | conservative \| fcc \| etsi \| mkk \| unrestricted | `conservative` |
| `net.if1_txpower` | regulatory \| max \| a number of dBm | `regulatory` |
| `net.if2_match` | a class (ether, wifi), a driver name, a bus location, or unset | unset |
| `net.if2_enabled` | true \| false | `false` |
| `net.if2_default` | true \| false | `false` |
| `net.if2_address` | an address and prefix, a.b.c.d/nn; unset asks DHCP | unset |
| `net.if2_gateway` | an address, a.b.c.d; unset takes what the lease offers | unset |
| `net.if2_dns` | up to two addresses, comma separated | unset |
| `net.if2_ssid` | a network name, up to 32 characters | unset |
| `net.if2_psk` | a passphrase of 8 to 63 characters, or 64 hex digits | unset |
| `net.if2_channel` | a number | `0` |
| `net.if2_regdomain` | conservative \| fcc \| etsi \| mkk \| unrestricted | `conservative` |
| `net.if2_txpower` | regulatory \| max \| a number of dBm | `regulatory` |
| `net.if3_match` | a class (ether, wifi), a driver name, a bus location, or unset | unset |
| `net.if3_enabled` | true \| false | `false` |
| `net.if3_default` | true \| false | `false` |
| `net.if3_address` | an address and prefix, a.b.c.d/nn; unset asks DHCP | unset |
| `net.if3_gateway` | an address, a.b.c.d; unset takes what the lease offers | unset |
| `net.if3_dns` | up to two addresses, comma separated | unset |
| `net.if3_ssid` | a network name, up to 32 characters | unset |
| `net.if3_psk` | a passphrase of 8 to 63 characters, or 64 hex digits | unset |
| `net.if3_channel` | a number | `0` |
| `net.if3_regdomain` | conservative \| fcc \| etsi \| mkk \| unrestricted | `conservative` |
| `net.if3_txpower` | regulatory \| max \| a number of dBm | `regulatory` |

## power

| key | accepts | default |
|---|---|---|
| `power.dim_after` | never \| 30s \| 1m \| 5m \| 10m \| 30m | `1m` |
| `power.blank_after` | never \| 30s \| 1m \| 5m \| 10m \| 30m | `10m` |
| `power.dim_to` | a number | `30` |
| `power.warn_at` | a number | `10` |
| `power.low_action` | warn \| screen_off \| sleep \| shut_down | `sleep` |
| `power.low_at` | a number | `5` |

## time

| key | accepts | default |
|---|---|---|
| `time.ntp` | true \| false | `true` |
| `time.server1` | a host name, or empty for none | `0.pool.ntp.org` |
| `time.server2` | a host name, or empty for none | `1.pool.ntp.org` |
| `time.server3` | a host name, or empty for none | `time.cloudflare.com` |
| `time.every_minutes` | a number | `60` |
| `time.zone` | a time zone, such as Europe/Brussels, or UTC | `UTC` |

## user

| key | accepts | default |
|---|---|---|
| `user.name` | a name of up to 32 characters | unset |

## open

| key | accepts | default |
|---|---|---|
| `open.picture` | a program's name, or empty for whichever will take it | unset |
| `open.text` | a program's name, or empty for whichever will take it | unset |
| `open.audio` | a program's name, or empty for whichever will take it | unset |
| `open.video` | a program's name, or empty for whichever will take it | unset |
| `open.archive` | a program's name, or empty for whichever will take it | unset |
| `open.document` | a program's name, or empty for whichever will take it | unset |
| `open.font` | a program's name, or empty for whichever will take it | unset |

## web

| key | accepts | default |
|---|---|---|
| `web.homepage` | an address, or empty for none | `https://lite.duckduckgo.com/lite/` |
| `web.images` | true \| false | `true` |
| `web.mobile` | true \| false | `true` |
| `web.styles` | true \| false | `true` |
| `web.theme` | auto \| light \| dark | `auto` |
| `web.ad_protection` | true \| false | `true` |
| `web.scripts` | true \| false | `true` |

