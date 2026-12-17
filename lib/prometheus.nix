# Prometheus rules shipped beside the service whose metrics they read.
#
#   lib.prometheusRules { inherit pkgs; name = "app"; src = ./alerts; }
#     → packages.prometheusRules / checks.prometheus-rules
#
# `src` holds `*.rules.yaml` and one promtool `tests.yaml`. The output is a
# directory of the rule files, for `services.prometheus.ruleFiles`. Building it
# is the validation, so a bad or untested rule never ships.
{
  prometheusRules =
    { pkgs, name, src }:
    pkgs.runCommand "${name}-prometheus-rules"
      {
        nativeBuildInputs = [
          pkgs.prometheus.cli
          pkgs.yq-go
        ];
      }
      ''
        cd ${src}
        shopt -s nullglob
        rules=(*.rules.yaml)
        if [ ''${#rules[@]} -eq 0 ]; then
          echo "no *.rules.yaml in ${src}" >&2
          exit 1
        fi
        promtool check rules "''${rules[@]}"
        promtool test rules tests.yaml

        # An alert with no test is not done: every alert needs an alertname case.
        yq -N '.groups[].rules[].alert | select(.)' "''${rules[@]}" | sort -u >$TMPDIR/alerts
        yq -N '.tests[].alert_rule_test[].alertname' tests.yaml | sort -u >$TMPDIR/tested
        untested=$(comm -23 $TMPDIR/alerts $TMPDIR/tested)
        if [ -n "$untested" ]; then
          echo "alerts without a promtool test in tests.yaml:" >&2
          echo "$untested" >&2
          exit 1
        fi

        mkdir -p $out
        cp "''${rules[@]}" $out/
      '';
}
