# The .rpm carries the files of the .deb. scripts/build-rpm.sh passes their
# directory as payload and the version as deb_version; rpmbuild adds the
# libraries the programs link.
Name:           topdrawer
Version:        %{deb_version}
Release:        1
Summary:        Launcher with drawers at the screen edges (experimental)
License:        Unlicense AND MIT AND (Apache-2.0 WITH Swift-exception) AND Unicode-3.0
URL:            https://github.com/L-K-M/TopDrawer
# The daemon opens, trashes and mounts with gio. Its unit needs the systemd
# user bus, which every Fedora and openSUSE desktop has.
Requires:       /usr/bin/gio
# Ejecting drives and the fallback for opening files.
Recommends:     udisks2
Recommends:     xdg-utils

%description
Top Drawer is a DragThing-style launcher: colored tabs anchored to the screen
edges that expand into drawers of apps, files, folders and URLs.

This package contains the background daemon (topdrawerd, a D-Bus session
service) and the experimental layer-shell frontend (topdrawer-shell) for
compositors that implement wlr-layer-shell: KDE Plasma 6, sway, hyprland,
COSMIC. On GNOME the daemon runs but the frontend exits by design. Enable the
daemon per user with 'systemctl --user enable --now topdrawerd'.

%install
mkdir -p %{buildroot}
cp -a %{payload}/. %{buildroot}/

%files
%{_bindir}/topdrawer-shell
%{_bindir}/topdrawerd
/usr/lib/systemd/user/topdrawerd.service
/usr/lib/topdrawer
%dir %{_datadir}/doc/topdrawer
%doc %{_datadir}/doc/topdrawer/README.md
%license %{_datadir}/doc/topdrawer/copyright
%license %{_datadir}/doc/topdrawer/Third-Party-Notices.txt
