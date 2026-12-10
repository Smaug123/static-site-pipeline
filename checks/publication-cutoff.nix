# Builds a tiny site with the website's own Hugo build script, at clocks either side of a post's
# date, to check that what's published depends on the clock given, not on when the build runs: a
# post dated after the clock is left out, one dated at or before it is in, and the templates' `now`
# is the clock too. Two builds at one clock are identical, and the script refuses to run without one.
{
  pkgs,
  buildHugo,
}: let
  site = pkgs.runCommand "publication-cutoff-site" {} ''
    mkdir -p $out/content/posts $out/layouts/_default
    cat > $out/hugo.toml <<'TOML'
    baseURL = "/"
    buildFuture = false
    disableKinds = ["taxonomy", "term", "RSS", "sitemap"]
    TOML
    cat > $out/content/posts/past.md <<'MD'
    ---
    title: "past"
    date: "2026-01-01T00:00:00Z"
    ---
    MD
    cat > $out/content/posts/scheduled.md <<'MD'
    ---
    title: "scheduled"
    date: "2026-12-11T00:00:00.0000000+00:00"
    ---
    MD
    echo '{{ range .Site.RegularPages }}page:{{ .Title }} {{ end }}now:{{ now.UTC.Format "2006-01-02T15:04:05Z" }}' > $out/layouts/index.html
    echo '{{ .Title }}' > $out/layouts/_default/single.html
    echo '{{ .Title }}' > $out/layouts/_default/list.html
  '';
in
  pkgs.runCommand "publication-cutoff" {nativeBuildInputs = [pkgs.hugo pkgs.diffutils];} ''
    build() {
      cp -r ${site} "$1-src" && chmod -R u+w "$1-src"
      sh ${buildHugo}/run.sh "$1-src" "$1" "$2"
    }
    expect() {
      grep -qF -- "$2" "$1/index.html" || { echo "$1 lacks '$2':"; cat "$1/index.html"; exit 1; }
    }
    refuse() {
      if grep -qF -- "$2" "$1/index.html"; then echo "$1 has '$2':"; cat "$1/index.html"; exit 1; fi
    }

    build before 2026-12-10T23:59:59Z
    expect before "page:past"
    refuse before "page:scheduled"
    expect before "now:2026-12-10T23:59:59Z"

    build at 2026-12-11T00:00:00Z
    expect at "page:scheduled"
    expect at "now:2026-12-11T00:00:00Z"

    build again 2026-12-11T00:00:00Z
    diff -r at again

    cp -r ${site} bare-src && chmod -R u+w bare-src
    if sh ${buildHugo}/run.sh bare-src bare 2>/dev/null; then
      echo "the build script ran without a clock"
      exit 1
    fi

    touch $out
  ''
