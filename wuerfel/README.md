# Würfel-Seite (d4 – d20)

Eine einzige Datei (`index.html`), ohne Server-Code, ohne externe Schriften oder Skripte – läuft auch offline.
Würfel d4, d6, d8, d10, d12, d20 · 1–20 Würfel · Modifikator −99…+99 · Vorteil/Nachteil beim einzelnen d20 · Verlauf der letzten 12 Würfe (nur im Browser gespeichert).
Zufall: `crypto.getRandomValues` mit Rejection Sampling (keine Modulo-Verzerrung).

## Unter einer eigenen Adresse ausliefern (Caddy, auf dem Server)
Voraussetzung: DNS-A-Eintrag `abc.klesro-web.de` → Server-IP. Dann im Caddyfile:
```
abc.klesro-web.de {
    root * /pfad/zum/Klaus/wuerfel
    file_server
    encode gzip
}
```
`sudo systemctl reload caddy` – das HTTPS-Zertifikat holt Caddy selbst. Nach einem Klaus-Update liegt die neue Seitenversion automatisch im Ordner.
