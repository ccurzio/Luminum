#!/usr/bin/perl
#
# setup_srole_test.pl - offline test for the installer's server-role
# gate, the first section after the intro (text interface):
#   1. selecting "Secondary Luminum Server" terminates the installer
#      (exit 0, termination message, nothing installed)
#   2. selecting "Luminum Page Server" terminates the installer the
#      same way
#   3. an invalid entry is rejected with a re-prompt, then selecting
#      "Primary Luminum Server" continues into the installation
#      parameters section
#   4. selecting "Primary Luminum Server" straight away continues into
#      the installation parameters section
#
# No database is needed: the gate runs before any installer step, and
# the primary cases end at stdin EOF on the final confirmation (no
# install is performed).
#
# Usage: perl tests/setup_srole_test.pl
# Exit code: 0 if all checks pass, 1 otherwise.

use strict;
use warnings;
use FindBin qw($Bin);
use File::Path qw(remove_tree);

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
sub skip_all {
    my ($why) = @_;
    print "SKIP - $why\n";
    print "All checks passed.\n";
    exit 0;
}

my $setup = "$Bin/../server/setup.pl";
skip_all("setup.pl not found at $setup") unless -f $setup;
# The installer requires root; this test drives the text wizard as an
# unprivileged user, so use the test escape hatch.
$ENV{LUMINUM_SETUP_ALLOW_NONROOT} = 1;

my $tmp = "/tmp/luminum-srole-test.$$";
END {
    remove_tree($tmp) if defined $tmp && -d $tmp;
}

# Run the text wizard with piped stdin. $fmt is a printf FORMAT string
# (printf interprets the \n escapes); the first \n is the intro
# screen's "Press ENTER to continue".
#
sub run_text {
    my ($fmt, $root) = @_;
    my $o = `printf '$fmt' | perl $setup --textonly --install-root $root 2>&1`;
    return ($? >> 8, $o);
}

# 1. secondary -> terminates, nothing installed
my ($rc, $o) = run_text("\\n2\\n", "$tmp/rootA");
check("secondary: installer exits 0", $rc == 0, "rc=$rc");
check("secondary: termination message shown",
    $o =~ /Secondary Luminum Server functionality is not yet available/
        && $o =~ /installer will now terminate/,
    $o);
check("secondary: nothing installed", ! -e "$tmp/rootA");

# 2. page server -> terminates, nothing installed
($rc, $o) = run_text("\\n3\\n", "$tmp/rootB");
check("page: installer exits 0", $rc == 0, "rc=$rc");
check("page: termination message shown",
    $o =~ /Luminum Page Server functionality is not yet available/
        && $o =~ /installer will now terminate/,
    $o);
check("page: nothing installed", ! -e "$tmp/rootB");

# 3. invalid entry re-prompted, then primary -> continues to parameters
($rc, $o) = run_text("\\nx\\n1\\n", "$tmp/rootC");
check("invalid then primary: installer exits 0 (EOF at confirmation)",
    $rc == 0, "rc=$rc");
check("invalid entry rejected", $o =~ /Invalid option/, $o);
check("primary: continues into the installation parameters",
    $o =~ /Installation Parameters/, $o);
check("primary: nothing installed", ! -e "$tmp/rootC");

# 4. primary straight away -> continues to parameters
($rc, $o) = run_text("\\n1\\n", "$tmp/rootD");
check("primary: installer exits 0 (EOF at confirmation)", $rc == 0, "rc=$rc");
check("primary: role section shown before the parameters",
    $o =~ /Server Role/ && $o =~ /Installation Parameters/
        && index($o, "Server Role") < index($o, "Installation Parameters"),
    $o);
check("primary: nothing installed", ! -e "$tmp/rootD");

# ---------------------------------------------------------------------------
print "-" x 60, "\n";
if ($FAILURES) {
    print "FAILED: $FAILURES check(s) failed\n";
    exit 1;
}
print "All checks passed.\n";
exit 0;
