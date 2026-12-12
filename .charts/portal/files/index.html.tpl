<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<title>{{ .Values.title }}</title>
<link rel="icon" href="/portal/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/portal/style.css?v={{ include "portal.version" . }}">
</head>
<body>
<header>
  <div class="wrap">
    <h1>{{ .Values.title }}</h1>
    {{- with .Values.intro }}
    <p class="intro">{{ . }}</p>
    {{- end }}
    {{- with .Values.flow }}
    <ol class="flow" aria-label="How data flows through the platform">
      {{- range . }}
      <li><b>{{ .name }}</b><span>{{ .note }}</span></li>
      {{- end }}
    </ol>
    {{- end }}
  </div>
</header>
<main class="wrap">
  {{- range $s, $section := .Values.sections }}
  <section aria-labelledby="s{{ $s }}">
    <h2 id="s{{ $s }}">{{ $section.name }}</h2>
    <div class="cards">
      {{- range $c, $card := $section.cards }}
      {{- $tag := ternary "a" "div" (hasKey $card "url") }}
      <{{ $tag }} class="card{{ if $card.facts }} wide{{ end }} c{{ $s }}-{{ $c }}"{{ with $card.url }} href="{{ tpl . $ }}" target="_blank" rel="noopener"{{ end }}>
        <span class="logo" aria-hidden="true">{{ $.Files.Get (printf "files/icons/%s.svg" $card.icon) | required (printf "no files/icons/%s.svg" $card.icon) | trim }}</span>
        <h3>{{ $card.name }}{{ if $card.url }}<span class="sr"> (opens in a new tab)</span>{{ end }}</h3>
        <p>{{ $card.description }}</p>
        {{- with $card.facts }}
        <dl>
          {{- range . }}
          <div><dt>{{ .label }}</dt><dd>{{ tpl .value $ }}</dd></div>
          {{- end }}
        </dl>
        {{- end }}
        <p class="access">{{ $card.access }}</p>
      </{{ $tag }}>
      {{- end }}
    </div>
  </section>
  {{- end }}
</main>
{{- with .Values.footer }}
<footer class="wrap"><p>{{ . }}</p></footer>
{{- end }}
</body>
</html>
