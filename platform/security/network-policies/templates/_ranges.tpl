{{- /*
The internet as a list of ranges, for GKE (docs/adr/0032-network-policies-on-dataplane-v2.md). The address space is halved again and
again: a half that is inside one of the ranges to leave out is dropped, a half that only overlaps one is halved further, and
the rest is printed, one range per line. No printed range then holds an address of a range that was left out.
*/ -}}

{{- /* The first and the last address of a range, as two numbers. Argument: the range as text. */ -}}
{{- define "np.bounds" -}}
{{- if not (regexMatch "^[0-9]{1,3}([.][0-9]{1,3}){3}/([0-9]|[12][0-9]|3[0-2])$" .) -}}
{{- fail (printf "%q is not an IPv4 range" .) -}}
{{- end -}}
{{- $parts := splitList "/" . -}}
{{- $address := 0 -}}
{{- range $octet := splitList "." (first $parts) -}}
{{- $address = add (mul $address 256) (atoi $octet) -}}
{{- end -}}
{{- $size := 1 -}}
{{- range until (int (sub 32 (atoi (last $parts)))) -}}
{{- $size = mul $size 2 -}}
{{- end -}}
{{- $start := sub $address (mod $address $size) -}}
{{- printf "%d %d" $start (sub (add $start $size) 1) -}}
{{- end -}}

{{- /* Print one half of the address space, or halve it further. Arguments: start, size, prefix, without (a list of bounds). */ -}}
{{- define "np.split" -}}
{{- $start := .start -}}
{{- $end := sub (add .start .size) 1 -}}
{{- $inside := false -}}
{{- $overlaps := false -}}
{{- range $bounds := .without -}}
{{- $first := index $bounds 0 -}}
{{- $last := index $bounds 1 -}}
{{- if and (le $first $start) (ge $last $end) -}}
{{- $inside = true -}}
{{- else if and (le $first $end) (ge $last $start) -}}
{{- $overlaps = true -}}
{{- end -}}
{{- end -}}
{{- if $inside -}}
{{- else if $overlaps -}}
{{- $half := div .size 2 -}}
{{- include "np.split" (dict "start" $start "size" $half "prefix" (add .prefix 1) "without" .without) -}}
{{- include "np.split" (dict "start" (add $start $half) "size" $half "prefix" (add .prefix 1) "without" .without) -}}
{{- else -}}
{{- printf "%d.%d.%d.%d/%d\n" (div $start 16777216) (mod (div $start 65536) 256) (mod (div $start 256) 256) (mod $start 256) .prefix -}}
{{- end -}}
{{- end -}}

{{- define "np.internetRanges" -}}
{{- $without := list -}}
{{- range $cidr := concat .Values.internetEgress.notInternet (list (include "np.vpcCidr" .) (include "np.controlPlaneCidr" .)) -}}
{{- $bounds := splitList " " (include "np.bounds" $cidr) -}}
{{- $without = append $without (list (int64 (first $bounds)) (int64 (last $bounds))) -}}
{{- end -}}
{{- include "np.split" (dict "start" (int64 0) "size" (int64 4294967296) "prefix" (int64 0) "without" $without) -}}
{{- end -}}
