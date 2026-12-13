# CI/CD — MS5 (Logistics & Delivery)

Ciclo completo de integración y entrega continua de MS5: hooks antes del commit, CI en cada pull
request con análisis y cobertura en SonarCloud, y release automático a una VM de AWS en cada push
a `main`, llamando por SSH a un script de la máquina. Después del release, el servidor queda
monitoreado con Dozzle.

```
git commit
   └─ .husky/pre-commit ── lint-staged (dotnet format sobre los .cs en stage)
                            → npm run test:unit (pruebas unitarias)

pull request hacia main o dev (abrir, actualizar, reabrir, ready for review o pedir review)
   └─ CI (ci.yml)
        ├─ build-and-test ── restore → format --verify-no-changes → build → pruebas
        └─ sonarcloud ────── build → pruebas con cobertura OpenCover → SonarCloud

merge a main (push a main), o Actions → Release → Run workflow (solo desde main)
   └─ Release (cd.yml)
        ├─ build ──── restore → build → pruebas con cobertura → SonarCloud → imagen a GHCR
        └─ release ── scp de compose + deploy.sh a /opt/ms5
                      ssh vm "/opt/ms5/deploy.sh sha-xxxxxxx"
                            ├─ docker login ghcr.io (token del job por stdin)
                            ├─ docker compose run --rm migrate (migraciones EF sobre Neon)
                            ├─ docker compose up -d api dozzle
                            ├─ espera /health
                            └─ si falla: vuelve a la imagen anterior y el job queda en rojo
                      curl http://<IP>:8080/health desde fuera
                      resumen del run: contenedores, CPU/RAM y últimos logs

producción
   └─ Dozzle en http://<IP>:9999 ── logs en vivo, CPU y memoria de cada contenedor (con login)
```

## Requisitos de la tarea y dónde se cumplen

| Requisito | Dónde |
|---|---|
| Pre-commit que formatea el código | `.husky/pre-commit` → `lint-staged` → `dotnet format whitespace` sobre los `.cs` en stage. Si el formato cambia un archivo, se re-agrega al commit; si falla, el commit se cancela |
| Pre-commit que ejecuta los unit tests | `.husky/pre-commit` → `npm run test:unit` → `dotnet test src/Nurtricenter.Test/...` con filtro de namespace |
| CI: compilación | `ci.yml`, job `Build, format & tests` |
| CI: análisis en SonarCloud | `ci.yml`, job `SonarCloud scan` |
| CI: cobertura en SonarCloud | `ci.yml`, job `SonarCloud scan` (OpenCover de `coverlet.runsettings`) |
| SonarCloud de `main` tras el merge | `cd.yml`, job `build`: análisis + cobertura sobre `main` en cada push a `main` |
| Build solo en PR o al pedir review | `ci.yml`: `pull_request` con `opened`, `synchronize`, `reopened`, `ready_for_review`, `review_requested`; sin `push` ni `workflow_dispatch` |
| Release con 2 jobs: compilación y release | `cd.yml`: job `build` (compila, prueba y publica la imagen) y job `release` (despliegue por SSH) |
| Release solo en push a `main` | `cd.yml`: `on: push: branches: [main]`; el `workflow_dispatch` está condicionado a `refs/heads/main` |
| Release en una VM por SSH y Docker | `deploy/deploy.sh` en la VM, llamado por SSH; el stack es `deploy/docker-compose.prod.yml` |
| Monitoreo después del release | Dozzle en el puerto 9999, más el resumen del run con estado, recursos y logs |
| `main` y `develop` bloqueadas para commit directo | Ruleset del repositorio para `main` y `dev` (ver *Proteger las ramas*) |

> **Nota sobre la rama:** este repositorio usa `dev` como rama de integración; cumple el rol de
> `develop` del enunciado. El CI y el ruleset apuntan a `main` y `dev`. Si la entrega exige el
> nombre literal `develop`, renombra la rama y actualiza las dos listas (`ci.yml` y el ruleset).

## Piezas

| Archivo | Qué hace |
|---|---|
| `.husky/pre-commit`, `package.json` | Hook de git: formato de los `.cs` en stage y pruebas unitarias. `npm install` lo activa |
| `.github/workflows/ci.yml` | CI en cada pull request a `main`/`dev` y al pedir review |
| `.github/workflows/cd.yml` | Release en cada push a `main`, o a mano desde `main`; el job `build` también ejecuta SonarCloud con cobertura sobre `main` |
| `Dockerfile` | Imagen multi-etapa de la API (también contiene el worker, que no se despliega aquí) |
| `deploy/docker-compose.prod.yml` | Stack de la VM: migraciones one-shot, API y Dozzle. Solo se exponen la API (8080) y Dozzle (9999) |
| `deploy/deploy.sh` | Script de la VM que aplica migraciones, actualiza la API y verifica `/health`, con rollback |
| `deploy/setup-server.sh` | Prepara una VM Ubuntu nueva: Docker, usuario `deploy`, clave SSH, `/opt/ms5`, `app.env`, rotación de logs, Dozzle y puertos |
| `src/Nurtricenter.Api/appsettings.Production.json` | Sink de consola de Serilog para que la API escriba logs en producción (los lee Dozzle) |

La imagen se publica en `ghcr.io/nur-tricenter/ms5-logistics-api`. El job usa el `GITHUB_TOKEN`
del workflow para publicar y para que la VM descargue la imagen, así que no hace falta una cuenta
de Docker Hub ni guardar un token en la VM.

MS5 se despliega en **modo API-only**: solo la API contra la base **Neon** existente. El worker,
PostgreSQL y RabbitMQ **no** forman parte de esta VM. Como consecuencia, el outbox no se publica y
el evento `PackageValidated` de MS3 no se consume en producción; es una limitación de la topología
elegida, no del pipeline. La API sigue siendo funcional contra Neon.

## Puesta en marcha en AWS (una sola vez)

La VM de producción está en **AWS EC2**. Los pasos van en orden; cada uno usa algo del anterior.
El costo aproximado es **USD 24 por mes** con una `t3.small` prendida (instancia, disco y Elastic
IP) en `sa-east-1`; con `t3.micro` baja a ~USD 13. Los créditos de la cuenta cubren varios meses.

### 0. Requisitos y seguridad

- Rol **Admin** en el repositorio de GitHub (para secretos y rulesets).
- Permisos de administración en el proyecto de SonarCloud.
- Node.js **>= 20.17** en tu PC (solo para Husky/lint-staged).
- `NUGET_USERNAME` / `NUGET_TOKEN` configurados en tu PC para el feed privado.
- El archivo `.env` local y `src/Nurtricenter.Api/appsettings.Development.json` contienen la
  cadena de Neon y tokens: están gitignoreados. **No los commitees, no los pegues en un chat y no
  los imprimas en terminales que guarden historial.** Si se compartieron, rótalos.
- El `.dockerignore` excluye `**/appsettings.Development.json`: un build local de Docker ya no
  puede hornear la cadena de Neon dentro de la imagen.

### 1. Preparar la cuenta de AWS

1. Crea o inicia sesión en la cuenta de AWS. Activa **MFA** en el usuario root.
2. **Billing and Cost Management → Credits**: confirma los créditos promocionales (o canjéalos).
3. **Billing → Budgets → Create budget** → **Monthly cost budget** de USD 15 (o USD 5 si vas a
   usar la VM poco tiempo) con tu correo.
4. Región: **South America (São Paulo) `sa-east-1`**, que es la región de la base Neon de este
   proyecto. Si tu host de Neon está en otra región, elige la misma; si no puedes, `us-east-1`
   funciona pero agrega latencia en cada consulta.

### 2. Generar la clave de GitHub Actions

En tu PC (PowerShell):

```powershell
ssh-keygen -t ed25519 -C "github-actions-ms5" -f "$HOME\.ssh\ms5-deploy"
```

Presiona Enter dos veces para dejarla sin passphrase. Quedan dos archivos: `ms5-deploy` (privada,
va solo al secreto de GitHub) y `ms5-deploy.pub` (pública, va a la VM). No subas ninguno al
repositorio ni los pegues en un chat.

### 3. Crear la instancia EC2

**EC2 → Instances → Launch instances**:

| Campo | Valor |
|---|---|
| Name | `ms5-cd` |
| Application and OS Images | **Ubuntu** → **Ubuntu Server 24.04 LTS**, arquitectura **64-bit (x86)** |
| Instance type | **t3.small** (2 vCPU, 2 GB). La `t3.micro` de 1 GB es la opción barata; con 2 GB de swap alcanza para una API + Dozzle, pero queda justa |
| Key pair (login) | **Create new key pair** → `ms5-admin`, tipo **ED25519**, formato **.pem**. Es tu llave de administrador, distinta de la de GitHub Actions |
| Network settings | **Edit** → *Auto-assign public IP*: **Enable** → *Create security group* `ms5-cd-sg` con estas reglas de entrada: |
| | **SSH**, TCP 22, origen `0.0.0.0/0` (GitHub Actions entra desde IPs que cambian; solo se entra con clave) |
| | **Custom TCP**, puerto **8080**, origen `0.0.0.0/0` (API y `/health`) |
| | **Custom TCP**, puerto **9999**, origen `0.0.0.0/0` (Dozzle, con usuario y contraseña) |
| Configure storage | **20 GiB**, tipo **gp3** |

**Launch instance** y espera a que *Instance state* diga **Running** y *Status check* **2/2 checks
passed**.

### 4. Fijar la IP pública (Elastic IP)

La IP pública normal cambia cada vez que se apaga y prende la VM, y rompería el secreto
`SSH_HOST`.

1. **EC2 → Network & Security → Elastic IPs → Allocate Elastic IP address → Allocate**.
2. Seleccionarla → **Actions → Associate Elastic IP address** → *Instance*: `ms5-cd` → **Associate**.

Esa dirección es la `<IP>` del resto de la guía.

### 5. Entrar a la VM

**EC2 → Instances → `ms5-cd` → Connect → EC2 Instance Connect → Connect**. Se abre una terminal
en el navegador con el usuario `ubuntu`, que tiene `sudo`. También puedes entrar desde la PC:

```powershell
ssh -i $HOME\Downloads\ms5-admin.pem ubuntu@<IP>
```

### 6. Preparar la VM

En la terminal de la VM, primero 2 GB de swap:

```bash
sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile && sudo mkswap /swapfile \
  && sudo swapon /swapfile && echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
```

Después copia y ejecuta el script de preparación. Desde tu PC:

```powershell
scp -i $HOME\Downloads\ms5-admin.pem `
  "C:\Dev\dotnet projects\NUR\FinalProject\ms5-logistics-and-delivery\deploy\setup-server.sh" `
  ubuntu@<IP>:/tmp/
```

En la VM, con la clave **pública** de GitHub Actions entre comillas:

```bash
sudo bash /tmp/setup-server.sh "ssh-ed25519 AAAA...resto-de-la-clave... github-actions-ms5"
```

La línea se obtiene en la PC con `Get-Content $HOME\.ssh\ms5-deploy.pub`. El script instala
Docker, crea el usuario `deploy` con esa clave, prepara `/opt/ms5`, configura la rotación de logs,
crea el usuario `admin` de Dozzle y al final imprime:

- la contraseña de Dozzle (guardada en `/opt/ms5/.dozzle-password`);
- la huella del servidor (línea que empieza con `<IP-PUBLICA>`), para el secreto
  `SSH_KNOWN_HOSTS`.

### 7. Cargar la conexión de Neon en la VM

El script creó `/opt/ms5/app.env` con el placeholder. Edítalo:

```bash
sudo nano /opt/ms5/app.env
```

Deja exactamente una línea (copia el valor de `ConnectionStrings__DefaultConnection` desde el
`.env` local o `appsettings.Development.json`; no lo imprimas en la terminal):

```
ConnectionStrings__DefaultConnection=Host=<host-neon>;Port=5432;Database=<db>;Username=<user>;Password=<password>;SSL Mode=VerifyFull;Channel Binding=Require;
```

Usa el **endpoint directo** de Neon (sin `-pooler`) para las migraciones. Guarda y ajusta permisos:

```bash
sudo chown deploy:deploy /opt/ms5/app.env && sudo chmod 600 /opt/ms5/app.env
```

Comprueba desde la PC que la clave de GitHub Actions entra:

```powershell
ssh -i $HOME\.ssh\ms5-deploy deploy@<IP> "docker --version && docker compose version"
```

Si imprime las versiones, la VM está lista.

### 8. Cargar los secretos en GitHub

Repositorio → **Settings → Secrets and variables → Actions → New repository secret**. Los de
NuGet/Sonar pueden existir del CI actual; verifícalos. Los `SSH_*` son nuevos:

| Secreto | Valor |
|---|---|
| `NUGET_USERNAME` | Tu usuario de GitHub |
| `NUGET_TOKEN` | Token clásico con `read:packages`, autorizado para la organización Nur-tricenter (SSO) |
| `SONAR_TOKEN` | Token generado en SonarCloud (**My Account → Security**) |
| `SSH_HOST` | La Elastic IP |
| `SSH_USER` | `deploy` |
| `SSH_PRIVATE_KEY` | Contenido completo de `ms5-deploy`, con las líneas `BEGIN` y `END` |
| `SSH_KNOWN_HOSTS` | Opcional: la línea que imprimió `setup-server.sh`, cambiando `<IP-PUBLICA>` por la Elastic IP |
| `SSH_PORT` | Opcional; `22` por defecto |

No cargues la conexión de Neon en GitHub: vive solo en `/opt/ms5/app.env`.

### 9. Configurar SonarCloud

1. Entra a [sonarcloud.io](https://sonarcloud.io) con la cuenta que administra la organización
   `nur-tricenter` e importa **Nur-tricenter/ms5-logistics-and-delivery** si aún no existe.
2. Verifica las claves: organización `nur-tricenter` (minúsculas) y proyecto
   `Nur-tricenter_ms5-logistics-and-delivery` (con la `N` mayúscula).
3. **Administration → Analysis Method → Automatic Analysis → OFF**. El análisis por CI y el
   automático no pueden convivir.
4. Genera el token de análisis y guárdalo como `SONAR_TOKEN` (paso 8).
5. Confirma que la GitHub App de SonarCloud está instalada en el repositorio para la decoración
   del PR.

### 10. Proteger las ramas

Github → **Settings → Rules → Rulesets → New branch ruleset**:

- *Ruleset name*: `ramas-principales`; *Enforcement status*: **Active**.
- *Target branches*: **Add target → Include by pattern** → `main`, y otra vez → `dev`.
- Reglas: **Restrict deletions**, **Require a pull request before merging** (0 aprobaciones
  obligatorias para que un solo integrante pueda mergear), **Require status checks to pass**
  (*Add checks* → `Build, format & tests` y `SonarCloud scan`) y **Block force pushes**.
- Deja la lista de bypass vacía.

Con esto nadie puede hacer push directo a esas ramas: todo entra por pull request, que es lo que
dispara el CI. Los nombres de los checks deben coincidir exactamente con los `name:` de los jobs;
aparezcan en el selector después del primer run de CI.

## Uso diario

Rama → PR a `dev` (corre el CI) → review y merge → PR `dev` → `main` (corre el CI) → merge →
Release → VM actualizada, sin pasos manuales. Cada release usa la imagen del commit exacto
(`sha-xxxxxxx`), así que se puede volver a una versión anterior en la VM con:

```bash
/opt/ms5/deploy.sh sha-<commit-anterior>
```

Si la imagen de GHCR es privada, pasa un PAT con `read:packages` por stdin:

```bash
printf '%s' "$PAT" | REGISTRY_USER=<usuario> /opt/ms5/deploy.sh sha-<commit-anterior>
```

También puedes lanzar el Release a mano desde **Actions → Release → Run workflow**, pero solo
sobre `main`: los jobs están condicionados a `refs/heads/main`.

## Verificación

1. **Hook local:** modifica un `.cs` con espacios, `git add` y `git commit`. lint-staged lo
   reformatea, lo re-agrega y luego corren las pruebas unitarias. Rompe una prueba unitaria y
   confirma que el commit se cancela.
2. **CI en el PR:** Actions muestra `Build, format & tests` y `SonarCloud scan` en verde; el PR
   no puede mergearse si falta un check requerido. SonarCloud muestra el análisis y cobertura > 0
   (la suite actual ronda el 70–80% de líneas).
3. **Release:** Actions → Release muestra los dos jobs. El build publica
   `ghcr.io/nur-tricenter/ms5-logistics-api:sha-xxxxxxx` y `:latest`, y actualiza el análisis de
   `main` en SonarCloud con cobertura; el release muestra el login a GHCR, las migraciones, el
   `up -d` y `MS5 sha-… responde`.
4. **Producción:**
   ```powershell
   curl.exe http://<IP>:8080/health
   ```
   Debe responder 200. Abre `http://<IP>:9999`, entra con `admin` y la contraseña de
   `/opt/ms5/.dozzle-password`, y confirma los logs de la API y el consumo de CPU/RAM.
5. **En la VM:**
   ```bash
   cat /opt/ms5/.current-tag
   cd /opt/ms5 && MS5_TAG=$(cat .current-tag) docker compose -f docker-compose.prod.yml ps
   cd /opt/ms5 && MS5_TAG=$(cat .current-tag) docker compose -f docker-compose.prod.yml logs --tail 50 api
   ```
   La API debe estar `healthy`; el contenedor de migraciones debe haber terminado con 0.

## Si algo falla

| Síntoma en el job | Causa probable |
|---|---|
| `Falta el secreto SSH_…` | No se cargó el secreto en el repositorio |
| `Faltan NUGET_USERNAME/NUGET_TOKEN` | Faltan los secretos del feed privado, o el token no tiene `read:packages`/SSO |
| `Permission denied (publickey)` | La clave pública no está en la VM, o `SSH_USER` no es `deploy` |
| `ssh: connect … timed out` | La VM está apagada, o el puerto 22 no está abierto en `ms5-cd-sg` |
| `deploy.sh` dice que faltan migraciones | La conexión de Neon no está en `/opt/ms5/app.env`, o el host/SSL es incorrecto |
| `/health no responde desde fuera` | La API no arrancó, o el puerto 8080 no está abierto en `ms5-cd-sg` |
| Dozzle no abre | El puerto 9999 no está abierto en `ms5-cd-sg` |
| `denied` al hacer pull de GHCR | La imagen no está vinculada al repositorio; en Packages → package → *Package settings*, da acceso al repo, o usa un PAT |
| SonarCloud falla con "Automatic Analysis" | Desactiva Automatic Analysis en Administration → Analysis Method |
| El coverage aparece en 0% | El job no encontró `TestResults/**/coverage.opencover.xml`; revisa que `coverlet.runsettings` se esté usando |

## Costos y limpieza

- **Pausar** (se puede retomar): **Instances → `ms5-cd` → Instance state → Stop instance**. Mientras
  está apagada solo se cobran el disco y la Elastic IP.
- **Borrar todo** (después de grabar y entregar):
  1. **Instances → `ms5-cd` → Instance state → Terminate instance**.
  2. **Elastic IPs** → seleccionarla → **Actions → Release Elastic IP addresses**. Una Elastic IP
     sin liberar sigue cobrando.
  3. Opcional: **Security Groups** → borrar `ms5-cd-sg`; **Key Pairs** → borrar `ms5-admin`; en
     GitHub, borrar los secretos `SSH_*`.
- Costo estimado con `t3.small` en `sa-east-1` prendida todo el mes: ~USD 18–19 de instancia +
  ~USD 3.65 de IPv4/Elastic IP + ~USD 1.6 de disco gp3 ≈ **USD 24/mes**. Con `t3.micro` ≈
  **USD 13/mes**. Los créditos de la cuenta cubren varios meses.

## Guion del video (1–2 minutos)

1. **(15 s)** Repo en GitHub: `.husky/pre-commit`, `ci.yml` y `cd.yml`. Haz un commit pequeño y
   muestra cómo corren el formato y las pruebas unitarias.
2. **(20 s)** Abre el PR: corre el **CI** (build y pruebas, SonarCloud con cobertura). Muestra que
   `dev`/`main` no aceptan push directo.
3. **(30 s)** Merge a `main`: arranca **Release** con sus dos jobs. Abre *Ejecutar deploy.sh en la
   VM* (migraciones, `pull`, `up -d`, `MS5 sha-… responde`) y el resumen del run.
4. **(15 s)** Navegador: `http://<IP>:8080/health`. En la VM: `cat /opt/ms5/.current-tag` muestra
   el nuevo sha.
5. **(15 s)** Dozzle en `http://<IP>:9999`: logs en vivo de la API, CPU y memoria.
6. **(5 s)** Cierre: «Hooks, CI con SonarCloud, release por SSH con Docker y monitoreo con Dozzle».
