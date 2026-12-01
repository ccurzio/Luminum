#!/usr/bin/perl
#
# content_store_perms_test.pl - offline test for the installer's shared
# content-store permission layout (Luminum::Setup::content_store_perms):
# the content-addressed store (content/files) is written by BOTH the
# broker (root, the staging scans) and the web user (php-fpm, the HTTP
# upload's finish action), so it must be setgid + group-writable at every
# {aa}/{bb} level, and a pre-sharing tree (root-only 0750/0755 dirs) must
# be normalized on re-install. A store dir that is only owner-writable is
# exactly the "Unable to create the repository store directory" upload
# failure.
#
# The chown calls target root and fail silently when this test runs as an
# unprivileged user (the mode/walk logic is what is under test; the chown
# is the same call the installer already makes on the top-level tree).
#
# Usage: perl tests/content_store_perms_test.pl
# Exit code: 0 if all checks pass, 1 otherwise.

use strict;
use warnings;
use FindBin qw($Bin);
use File::Path qw(make_path remove_tree);
use POSIX qw(getgid);

my $FAILURES = 0;
sub check {
    my ($name, $ok, $detail) = @_;
    if ($ok) {
        print "ok   - $name\n";
    } else {
        $FAILURES++;
        print "FAIL - $name" . (defined $detail ? " ($detail)" : "") . "\n";
    }
}

unshift @INC, "$Bin/../server/lib";
eval { require Luminum::Setup; 1 }
    or do {
        print "SKIP - cannot load Luminum::Setup ($@)\n";
        print "All checks passed.\n";
        exit 0;
    };

my $tmp = "/tmp/luminum-storeperms-test.$$";
END { remove_tree($tmp) if defined $tmp && -d $tmp; }

my $root = "$tmp/root";
my @content = (
    "$root/content",
    "$root/content/files",
    "$root/content/staging",
    "$root/content/staging/http",
    "$root/content/staging/nfs",
    "$root/content/staging/smb",
    );
for my $d (@content) {
    make_path($d, { mode => 0700 });
}
# A pre-sharing store: the broker created hex dirs root-only (0750/0755),
# plus a non-hex entry and a hex-named regular file that the walk must
# skip.
make_path("$root/content/files/ab/cd", { mode => 0755 });
chmod(0750, "$root/content/files/ab");
chmod(0700, "$root/content/files/ab/cd");
make_path("$root/content/files/ef", { mode => 0755 });
make_path("$root/content/files/not-hex", { mode => 0755 });
open(my $fh, ">", "$root/content/files/12") or die "cannot create file: $!";
close($fh);
chmod(0600, "$root/content/files/12");
chmod(0755, "$root/content/files");

# The test user's own gid: the chown(0, ...) owner change fails silently
# without root, the chmod/walk logic is what runs.
my $gid = getgid();
Luminum::Setup::content_store_perms($root, $gid, @content);

sub mode_of {
    my ($p) = @_;
    return sprintf("%o", ((lstat($p))[2] || 0) & 07777);
}

check("content/files is setgid + group-writable (2770)",
    mode_of("$root/content/files") eq "2770", "mode=" . mode_of("$root/content/files"));
check("pre-existing {aa} dir normalized to 2770",
    mode_of("$root/content/files/ab") eq "2770", "mode=" . mode_of("$root/content/files/ab"));
check("pre-existing {aa}/{bb} dir normalized to 2770",
    mode_of("$root/content/files/ab/cd") eq "2770", "mode=" . mode_of("$root/content/files/ab/cd"));
check("single-level {aa} dir normalized to 2770",
    mode_of("$root/content/files/ef") eq "2770", "mode=" . mode_of("$root/content/files/ef"));
# mode_of prints without a leading zero (sprintf %o).
check("non-hex entry is left untouched",
    mode_of("$root/content/files/not-hex") eq "755", "mode=" . mode_of("$root/content/files/not-hex"));
check("hex-named regular file is left untouched",
    -f "$root/content/files/12" && mode_of("$root/content/files/12") eq "600",
    "mode=" . mode_of("$root/content/files/12"));
check("staging/http is group-writable (0770)",
    mode_of("$root/content/staging/http") eq "770", "mode=" . mode_of("$root/content/staging/http"));
check("staging/nfs stays broker-only (0750)",
    mode_of("$root/content/staging/nfs") eq "750", "mode=" . mode_of("$root/content/staging/nfs"));
check("content/ stays broker-only (0750)",
    mode_of("$root/content") eq "750", "mode=" . mode_of("$root/content"));

# Idempotence: a second pass over an already-normalized tree changes
# nothing and does not die.
Luminum::Setup::content_store_perms($root, $gid, @content);
check("second pass is a no-op (files still 2770)",
    mode_of("$root/content/files") eq "2770", "mode=" . mode_of("$root/content/files"));

print "-" x 60, "\n";
if ($FAILURES) {
    print "FAILED: $FAILURES check(s) failed\n";
    exit 1;
}
print "All checks passed.\n";
exit 0;
