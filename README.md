# Paradas en vivo

App de Android para que los taxistas informen cuántos taxis hay en cada parada.

- `lib/main.dart`: toda la app (paradas configurables arriba del archivo).
- `database.rules.json`: reglas para Firebase Realtime Database.
- `.github/workflows/build.yml`: GitHub compila el .apk y lo publica en *Releases* → «ultima».

Para conectar el servidor: en GitHub, Settings → Secrets and variables → Actions → Variables,
crea `FIREBASE_URL` con la URL de tu Realtime Database. Sin ella, la app funciona en modo demo.
