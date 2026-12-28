# Wi-Fi

With no saved Wi-Fi network in range, the uConsole makes its own, so a phone
can reach rxd and SSH with no router or internet around. The `wifi` section
of setup.sh installs it. Saved networks work as they always did.

## Joining from a phone

When the network comes up, the uConsole's screen fills with its name, its
password, the address to open, and a QR code. Scan the code with the phone's
camera, or type the password: three short words, lowercase, run together.
Then open **<http://cp.local>**. `q` closes the screen, and `radio wifi`
brings it back.

What to expect:

- **The phone may say there is no internet, or ask whether to stay
  connected.** There is none: the uConsole doesn't share a connection. Choose
  to stay.
- **If the page doesn't open, turn mobile data off.** Some phones send
  everything over mobile data when the Wi-Fi has no internet, the uConsole's
  address included.
- **If `cp.local` isn't found, open <http://10.0.0.1>.** Older Android phones
  can't look up `.local` names. Neither address needs `:8073`.
- If the browser searches the web instead, type the `http://` too.
- The phone remembers the network, so next time it can join by itself.

## When it switches

There is one radio, so it is either on a saved network or it is the access
point. A service, `rx-wifi`, decides:

- **It gives up on saved networks after about 30 seconds,** at boot and again
  after losing one, and only once at least two scans have finished without
  seeing any. A slow first scan makes it wait longer. If a saved
  network is in range but won't connect (a changed password, say), it waits
  two minutes.
- **It goes back to a saved network only when nobody is connected,** and
  nobody has been for five minutes. It never drops a connected phone.
- **While nobody is connected it looks for a saved network every five
  minutes.** If the Wi-Fi driver can't scan while it is an access point, the
  network goes off the air for several seconds to look, every fifteen minutes.

"Saved" means a network NetworkManager joins by itself (autoconnect on).

## `radio wifi`

| Command | What it does |
|---|---|
| `radio wifi` | Show the name, password and QR code again. Over SSH it prints them |
| `radio wifi status` | What the Wi-Fi is doing, how many devices are connected, the Wi-Fi country |
| `radio wifi on` | Use its own network now, even with a saved one in range. This drops an SSH session that came through the saved one |
| `radio wifi off` | Never use its own network |
| `radio wifi auto` | Back to normal |
| `radio wifi set` | Change the name or password |

`on` and `off` last until you change them or reboot.

## The name and password

The name is `uconsole`. The password is made once, on the device, from its
secure random source, and kept in `/etc/rx/wifi.conf`, which only root can
read. Re-running setup.sh or `maint` keeps both. They are never logged. The
desktop user can show them through one sudo rule, for `rx-wifi`.

Three words from a list of 1,229 give about 30 bits: plenty against someone
guessing at the network, but someone nearby who records a phone joining could
work it out offline, in under an hour on a fast graphics card. rxd has no
login, so this password is what protects it. For more, set a longer one with
`radio wifi set`, up to 63 characters.

## What it lets in

The firewall already admits SSH from anywhere and rxd's port 8073 from
private addresses, which 10.0.0.0/24 is. Three things are added, on the Wi-Fi
interface and only while it is the access point: DHCP, so phones get an
address; mDNS, so they find `cp.local`; and port 80, which goes to rxd's 8073.
No DNS is served, nothing is forwarded, and phones are told of no router.

## The country

The network is WPA2 on 2.4 GHz channel 6, which is allowed everywhere. The
script doesn't guess the Wi-Fi country, and Raspberry Pi images can keep Wi-Fi
switched off until it is set. `radio wifi status` says when that is so. Set it
with `sudo raspi-config`: Localisation Options, WLAN Country.

## When it doesn't work

```bash
radio wifi status
journalctl -u rx-wifi                  # every switch, and why
journalctl -u 'rx-wifi-dhcp@*'         # addresses handed to phones
journalctl -u 'rx-wifi-name@*'         # cp.local
```

It needs NetworkManager, which Rex's image uses. Without it, setup.sh says so
and everything else still works.

`python3 tests/test_wifi.py` runs the switching logic against a pretend
NetworkManager, on any machine.
