#!/bin/zsh
# Fails when a text file of the repo spells a word the British way: the project uses American
# spelling and grammar everywhere (ofs-gpu). Matches whole words, case-insensitively,
# and the words inside identifiers (camelCase parts such as centreBefore, SessionNameSanitisingTests).
#
# Usage: scripts/check-spelling.zsh [--list]
#   (no flag)  prints file:line:word for each hit; exits 1 when any remain
#   --list     prints hit counts by word and exits 0
#
# File names are checked too (reported as line 0).
# Scope: every tracked file plus untracked files git does not ignore (a file renamed with mv is
# untracked until it is committed), text files only.
# Not scanned: captured or recorded data (harness/vendor, harness/corpus, harness/results, any
# results/ folder, research/evidence, *.log, *.ndjson, Package.resolved), third-party texts
# (LICENSE and NOTICE files, the Public Suffix List, patches against vendored SDKs, go.sum),
# .beads and build/.
# A line that names a British spelling on purpose (a note listing them, this list) carries the marker
# "spelling-ok" and is skipped.
set -uo pipefail
export LC_ALL=C

root=${0:A:h:h}
cd $root || exit 2

mode=check
case ${1:-} in
  "") ;;
  --list) mode=list ;;
  *) print -u2 "usage: check-spelling.zsh [--list]"; exit 2 ;;
esac

# Repo-relative path patterns (zsh globs) that are not ours to respell.
excluded=(
  'harness/vendor/*' 'harness/corpus/*' 'harness/results/*' '*/results/*' 'research/evidence/*'
  '*.log' '*.ndjson' '*.patch' 'go.sum' '*/go.sum' 'Package.resolved' '*/Package.resolved'
  'LICENSE' '*/LICENSE' '*/LICENSE-*' 'NOTICE' '*/NOTICE'
  'Sources/Credentials/PublicSuffixData/*'
  '.beads/*' 'build/*' '.build/*' '*/__pycache__/*'
  'scripts/check-spelling.zsh'
)

# Names other software defines; each is removed from a line before the line is scanned, so keep the
# list short. (aria-labelledby and the labelledby attribute never match: the word must end where a
# lowercase letter would not follow.)
allowed=(
  # DOM/ARIA property names.
  ariaLabelledByElements ariaLabelledBy
  # Foundation, Swift and URLSession names.
  isCancelled CancellationError NSUserCancelledError NSURLErrorCancelled
  NSURLErrorUserCancelledAuthentication userCancelled NSPrintPanelResultCancelled
  # The MCP protocol names its cancellation notification "notifications/cancelled".
  'notifications/cancelled'
  # Network.framework NWConnection.State.cancelled (harness/gate's loopback server).
  '\.failed, \.cancelled: resume'
)

# British spellings, one regex fragment each (suffixes written out).
words=(
  'colour(?:s|ed|ing|ings|ful|less|ise|ises|ised|ising)?' 'behaviours?' 'behavioural(?:ly)?'
  'licences?' 'sublicences?' 'centre[sd]?' 'centring' 'centrepieces?'
  'judgements?' 'labelled' 'labelling' 'cancelled' 'cancelling'
  'travell(?:ed|ing|er|ers)' 'modell(?:ed|ing|er|ers)' 'signall(?:ed|ing)'
  'honour(?:s|ed|ing|able|ably)?' 'favour(?:s|ed|ing|ite|ites|able|ably)?'
  'neighbour(?:s|ing|ly|hood|hoods)?' 'harbours?' 'humours?' 'rumours?' 'savours?' 'vapours?'
  'grey(?:s|ed|ing|ish|er|est)?'
  'levell(?:ed|ing|er)' 'fuell(?:ed|ing)' 'channell(?:ed|ing)' 'tunnell(?:ed|ing)' 'dialled' 'dialling'
  'totall(?:ed|ing)' 'equall(?:ed|ing)' 'marshall(?:ed|ing)' 'pencilled' 'quarrelled'
  'counsell(?:or|ors|ed|ing)' 'jewellery' 'woollen' 'skilful(?:ly)?' 'wilful(?:ly)?' 'instalments?'
  'fulfils?' 'fulfil' 'fulfilments?' 'enrols?' 'enrolments?' 'instil' 'distil' 'appal'
  'acknowledgements?' 'artefacts?' 'catalogues?' 'programmes?' 'analogues?'
  'theatres?' '(?:centi|milli|kilo)?metres?' 'fibres?' 'litres?' 'calibre' 'sombre' 'lustre' 'spectre'
  'whilst' 'amongst' 'learnt' 'spelt' 'towards' 'afterwards' 'defences?' 'offences?' 'pretence'
  'sceptic(?:s|al|ally|ism)?' 'aluminium' 'ageing' 'cheques?' 'manoeuvr(?:e|es|ed|ing)' 'storeys?'
  'enquir(?:y|ies|e|es|ed|ing)' 'practis(?:e|es|ed|ing)' 'kerbs?' 'tyres?' 'ploughs?' 'moulds?'
  'draughts?' 'sulphur' 'oestrogen' 'foetus' 'paediatric' 'anaesthetic' 'encyclopaedia'
  # Words that take -ize in American: a stem, then -e, -es, -ed, -ing, -ation and the like.
  '(?:sanitis|serialis|normalis|recognis|realis|organis|minimis|maximis|customis|initialis|prioritis|summaris|authoris|optimis|synchronis|categoris|standardis|visualis|utilis|specialis|finalis|localis|generalis|characteris|virtualis|centralis|randomis|capitalis|memoris|materialis|stabilis|legitimis|criticis|apologis|mobilis|neutralis|formalis|equalis|harmonis|penalis|scrutinis|itemis|symbolis|tokenis|modernis|idealis|naturalis|personalis|digitis|monetis|systematis|privatis|publicis|routinis|hyphenis|parameteris|vectoris|jeopardis|hospitalis|colonis|revolutionis|subsidis|crystallis|moralis|socialis|rationalis|regularis|sympathis|energis)(?:e|es|ed|ing|ation|ations|er|ers|able)'
  '(?:analys|paralys|catalys)(?:e|ed|ing|er|ers)'  # "analyses" is also the noun plural: not listed
  'emphasis(?:e|es|ed|ing)'
)

typeset -a files
for f in ${(f)"$(git ls-files -co --exclude-standard)"}; do
  [[ -f $f ]] || continue
  skip=0
  for p in $excluded; do [[ $f == ${~p} ]] && { skip=1; break; }; done
  (( skip )) || files+=$f
done

alt=${(j:|:)words}
allow=${(j:|:)allowed}
perl_script='
  my ($alt, $allow, $list) = @ARGV[0..2]; splice(@ARGV, 0, 3);
  my $re = qr/(?:(?<![A-Za-z])(?i:(?:$alt))(?![a-z])|(?<=[a-z0-9])(?=[A-Z])(?i:(?:$alt))(?![a-z]))/;
  my $allowre = length($allow) ? qr/(?<![A-Za-z])(?:$allow)(?![A-Za-z])/ : undef;
  my %count;
  for my $file (@ARGV) {
    # The file name counts too (line 0).
    while ($file =~ /($re)/g) { if ($list) { $count{lc $1}++ } else { print "$file:0:$1\n" } $found = 1; }
    open(my $fh, "<", $file) or next;
    next if -B $fh;
    while (my $line = <$fh>) {
      next if index($line, "spelling-ok") >= 0;
      $line =~ s/$allowre//g if $allowre;
      while ($line =~ /($re)/g) {
        my $w = $1;
        if ($list) { $count{lc $w}++ } else { print "$file:$.:$w\n" }
        $found = 1;
      }
    }
    close $fh;
  }
  if ($list) { print "$count{$_} $_\n" for sort { $count{$b} <=> $count{$a} || $a cmp $b } keys %count; exit 0 }
  exit($found ? 1 : 0);
'
if [[ $mode == list ]]; then
  perl -e $perl_script -- $alt $allow 1 $files
else
  perl -e $perl_script -- $alt $allow 0 $files
  rc=$?
  (( rc == 0 )) || print -u2 "check-spelling.zsh: British spellings remain (see above); use the American spelling (ofs-gpu)"
  exit $rc
fi
