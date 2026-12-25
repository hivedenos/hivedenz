Name:           hivedenz
Version:        %{hivedenz_version}
Release:        1%{?dist}
Summary:        Linux storage manager with an embedded web interface
License:        LicenseRef-NotProvided
ExclusiveArch:  x86_64 aarch64
Requires(post): coreutils
Requires:       snapraid
Suggests:       mergerfs
Suggests:       snapraid-daemon
Source0:        hivedenz
Source1:        hivedenz.service
Source2:        config.json
Source3:        generate-token
Source4:        snapraidd@.service

# The input is already built in the matching Fedora image by Zig.
%global debug_package %{nil}

%description
Hivedenz provides a web interface and REST API for managing Linux storage.

%install
install -Dm755 %{SOURCE0} %{buildroot}%{_bindir}/hivedenz
install -Dm644 %{SOURCE1} %{buildroot}/usr/lib/systemd/system/hivedenz.service
install -Dm644 %{SOURCE4} %{buildroot}%{_sysconfdir}/systemd/system/snapraidd@.service
install -Dm644 %{SOURCE2} %{buildroot}%{_sysconfdir}/hivedenz/config.json
install -Dm755 %{SOURCE3} %{buildroot}%{_prefix}/lib/hivedenz/generate-token

%post
%{_prefix}/lib/hivedenz/generate-token %{_sysconfdir}/hivedenz/token

%files
%dir %{_prefix}/lib/hivedenz
%{_prefix}/lib/hivedenz/generate-token
%{_bindir}/hivedenz
/usr/lib/systemd/system/hivedenz.service
%config(noreplace) %{_sysconfdir}/systemd/system/snapraidd@.service
%dir %{_sysconfdir}/hivedenz
%config(noreplace) %{_sysconfdir}/hivedenz/config.json
