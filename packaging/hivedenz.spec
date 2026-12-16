Name:           hivedenz
Version:        %{hivedenz_version}
Release:        1%{?dist}
Summary:        Linux storage manager with an embedded web interface
License:        LicenseRef-NotProvided
ExclusiveArch:  x86_64 aarch64
Suggests:       mergerfs
Source0:        hivedenz

# The input is already built in the matching Fedora image by Zig.
%global debug_package %{nil}

%description
Hivedenz provides a web interface and REST API for managing Linux storage.

%install
install -Dm755 %{SOURCE0} %{buildroot}%{_bindir}/hivedenz

%files
%{_bindir}/hivedenz
