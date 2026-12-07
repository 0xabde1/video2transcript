<div align="center">

<img src="docs/icon.png" width="112" alt="">

# video2transcript

**Le cours en vidéo, rendu par écrit.**<br>
Collez la page du cours, lancez la lecture : le texte arrive dans un fichier.

![macOS 13+](https://img.shields.io/badge/macOS-13%2B-1c1c1c?logo=apple&logoColor=white)
![Windows 10 · 11](https://img.shields.io/badge/Windows-10%20%C2%B7%2011-1c1c1c?logo=windows&logoColor=white)
![Transcription 100 % locale](https://img.shields.io/badge/transcription-100%C2%A0%25%20locale-7a2e2e)
![Sortie .txt](https://img.shields.io/badge/sortie-.txt-7a2e2e)
![Licence MIT](https://img.shields.io/badge/licence-MIT-1c1c1c)

[**Télécharger pour macOS**](https://github.com/0xabde1/video2transcript/releases/latest/download/video2transcript-macos.zip) &nbsp;·&nbsp; [**Télécharger pour Windows**](https://github.com/0xabde1/video2transcript/releases/latest/download/video2transcript-windows-x64.zip)

<br>

<img src="docs/windows-progress.png" width="720" alt="Transcription en cours : étape, pourcentage, durée d'audio traitée, temps restant">

</div>

<br>

## En bref

Les cours filmés sont longs à réécouter et impossibles à survoler. video2transcript en tire un texte que l'on peut lire, annoter et fouiller.

- **Rien à chercher.** On donne l'adresse de la page ; l'application trouve elle-même le flux qui contient le son.
- **Rien n'est envoyé.** La reconnaissance vocale tourne sur votre ordinateur, avec [Whisper](https://github.com/ggml-org/whisper.cpp).
- **Rien à installer.** Tout est dans l'application ; seul le modèle de reconnaissance vocale se télécharge, une fois, au premier usage.
- **Rien à deviner.** L'écran dit à chaque instant ce qui se passe, où en est l'audio et combien de temps il reste.

```mermaid
flowchart LR
    A["Page du cours"] -->|navigateur intégré| B["Flux audio"]
    B -->|ffmpeg| C["Son"]
    C -->|Whisper, en local| D["Transcription .txt"]
```

## Aperçu

### L'écran d'accueil

| macOS | Windows |
|:---:|:---:|
| <img src="docs/macos.png" width="400" alt="Écran d'accueil sur macOS"> | <img src="docs/windows.png" width="400" alt="Écran d'accueil sur Windows"> |

### Le navigateur intégré

La page du cours s'ouvre dans l'application. On s'y connecte comme dans un navigateur ordinaire, on lance la vidéo, et le bandeau du bas suit la recherche du son jusqu'à le trouver. La page se referme alors toute seule et la transcription démarre.

<div align="center">

**1 · On lance la vidéo**<br>
<img src="docs/browser-1-lecture.png" width="720" alt="Navigateur intégré sur une page de cours : le bandeau invite à lancer la lecture">

<br><br>

**2 · L'application cherche le flux qui contient le son**<br>
<img src="docs/browser-2-recherche.png" width="720" alt="La vidéo est en lecture ; le bandeau indique la recherche de la piste son">

<br><br>

**3 · Son trouvé, la transcription démarre**<br>
<img src="docs/browser-3-trouve.png" width="720" alt="Le bandeau passe au vert : son trouvé, la fenêtre va se fermer">

<sub>Page de démonstration fictive, lisant un flux d'exemple public d'Apple.</sub>

</div>

### Fin de la transcription

<div align="center">
<img src="docs/windows-done.png" width="560" alt="Transcription terminée : durée transcrite, nombre de mots, boutons pour ouvrir ou copier le texte">
</div>

<br>

## Installation

### macOS

> macOS 13 Ventura ou plus récent · Apple Silicon ou Intel (une seule application pour les deux) · 2 Go libres

1. Téléchargez [**`video2transcript-macos.zip`**](https://github.com/0xabde1/video2transcript/releases/latest/download/video2transcript-macos.zip).
2. Ouvrez l'archive, puis glissez **video2transcript** dans **Applications**.
3. Levez le blocage de macOS (l'application n'est pas signée par un développeur identifié) en collant cette ligne dans le Terminal :

   ```bash
   xattr -dr com.apple.quarantine /Applications/video2transcript.app
   ```

C'est tout : ffmpeg et Whisper sont inclus dans l'application. La première transcription télécharge le modèle de reconnaissance vocale (1,6 Go, ou 470 Mo sur un Mac Intel), une fois pour toutes, avec sa progression à l'écran.

<details>
<summary><b>Sans Terminal pour l'étape 3</b></summary>
<br>

Double-cliquez sur l'application et fermez l'avertissement. Ouvrez ensuite **Réglages Système → Confidentialité et sécurité**, descendez jusqu'à la ligne qui mentionne video2transcript et cliquez sur **Ouvrir quand même**.

</details>

<details>
<summary><b>« Operation not permitted » ou « l'application est endommagée »</b></summary>
<br>

C'est la quarantaine que macOS applique à tout ce qui arrive par internet ou AirDrop. La commande `xattr` de l'étape 3 la lève.

</details>

### Windows

> Windows 10 ou 11, 64 bits · 2,5 Go libres · aucun droit d'administrateur

1. Téléchargez [**`video2transcript-windows-x64.zip`**](https://github.com/0xabde1/video2transcript/releases/latest/download/video2transcript-windows-x64.zip).
2. Clic droit sur l'archive → **Extraire tout…**, vers un emplacement durable comme `Documents`.
3. Dans le dossier obtenu, double-cliquez sur **`video2transcript.exe`**.
4. Windows affiche « Windows a protégé votre ordinateur » : cliquez sur **Informations complémentaires**, puis **Exécuter quand même**.

C'est tout : ffmpeg et Whisper sont déjà dans l'archive. La première transcription télécharge le modèle de reconnaissance vocale (1,6 Go), une fois pour toutes.

> [!IMPORTANT]
> `video2transcript.exe` et le dossier `tools` doivent rester côte à côte. Pour un accès rapide, créez un raccourci vers l'exe plutôt que de le déplacer.

<details>
<summary><b>Un message réclame un composant Microsoft</b></summary>
<br>

| Message | À installer |
|---|---|
| Il manque le « Microsoft Visual C++ Redistributable » | [vc_redist.x64.exe](https://aka.ms/vs/17/release/vc_redist.x64.exe) |
| Le composant d'affichage web (WebView2) est introuvable | [Microsoft Edge WebView2](https://go.microsoft.com/fwlink/p/?LinkId=2124703), déjà présent sur Windows 11 et la plupart des Windows 10 |

</details>

### Mises à jour

Au lancement, l'application regarde si une version plus récente a été publiée. Si c'est le cas, un bandeau propose **Mettre à jour** : la nouvelle version est téléchargée, installée à la place de l'ancienne, puis l'application redémarre. Réglages, modèles et connexion au site du cours sont conservés.

La version 1.0.0 n'a pas cette fonction : depuis celle-ci, retéléchargez l'archive une dernière fois.

## Utilisation

| | |
|:---:|---|
| **1** | **Collez l'adresse de la page** où vous regardez le cours, celle de la barre d'adresse du navigateur. Un lien YouTube, un lien direct (`.m3u8`, `.mp4`) ou un fichier déposé dans la fenêtre conviennent aussi. |
| **2** | **Cliquez sur « Ouvrir la page ».** Elle s'affiche dans l'application. Connectez-vous si elle le demande, puis lancez la vidéo. Dès que le son est repéré, la page se referme toute seule. |
| **3** | **Laissez tourner.** La fenêtre peut passer en arrière-plan ; un son signale la fin. |
| **4** | **Récupérez le texte** dans `Documents/Transcriptions`, ou copiez-le d'un clic. |

La connexion au site du cours est mémorisée : la fois suivante, la page s'ouvre déjà connectée.

**Vidéo YouTube.** Collez son lien (`youtube.com/watch?v=…` ou `youtu.be/…`) et cliquez sur **Transcrire** : la page ne s'ouvre pas, le son est téléchargé directement et le fichier prend le titre de la vidéo.

**Réglages.** Langue parlée (français par défaut, détection automatique possible), dossier de sortie et précision :

| Précision | Modèle | Pour qui |
|---|---|---|
| **Meilleure** | 1,6 Go | Réglage par défaut sur Mac Apple Silicon et sur PC récent |
| **Rapide** | 470 Mo | Mac Intel (réglage par défaut) ou PC modeste ; quelques erreurs de plus |
| **Brouillon** | 75 Mo | Pour un aperçu immédiat ; peu fiable |

Chaque modèle se télécharge la première fois qu'il est choisi, puis reste sur l'ordinateur.

## Questions fréquentes

<details>
<summary><b>Combien de temps prend une transcription ?</b></summary>
<br>

Sur un Mac Apple Silicon, environ cinq minutes par heure de cours en précision **Meilleure** : la reconnaissance tourne sur la puce graphique. Un cours de 2 h 10 a été transcrit en 10 minutes sur un M2 Pro.

Sur un Mac Intel et sous Windows, le calcul repose sur le processeur seul. C'est nettement plus lent et très variable d'une machine à l'autre. C'est pourquoi les Mac Intel démarrent en précision **Rapide** ; sous Windows, choisissez-la si l'attente est trop longue. Le modèle est plus léger, au prix de quelques erreurs de plus.

</details>

<details>
<summary><b>Mes cours sont-ils envoyés quelque part ?</b></summary>
<br>

Non. Le son est téléchargé depuis le site du cours vers votre ordinateur, puis transcrit sur place. Internet ne sert qu'à ce téléchargement, à celui du modèle la première fois, et à la vérification des mises à jour au lancement.

</details>

<details>
<summary><b>« Cette source n'a pas de piste son »</b></summary>
<br>

Certaines plateformes diffusent l'image et le son dans deux flux distincts, et le lien que vous avez collé est celui de l'image. Collez plutôt l'adresse de la **page** : l'application choisit alors le bon flux.

</details>

<details>
<summary><b>La page s'ouvre, mais rien n'est repéré</b></summary>
<br>

La vidéo doit être réellement en lecture ; laissez-la tourner quelques secondes. Si rien ne vient, la plateforme protège sans doute ses vidéos par DRM. L'application ne peut pas les récupérer et ne cherche pas à contourner cette protection.

</details>

<details>
<summary><b>Une vidéo YouTube ne se télécharge pas</b></summary>
<br>

YouTube change souvent sa façon de livrer les vidéos. Quand un téléchargement échoue, l'application récupère d'elle-même la dernière version de son composant YouTube ([yt-dlp](https://github.com/yt-dlp/yt-dlp)) et réessaie. Restent hors de portée les vidéos privées, réservées aux membres ou soumises à une limite d'âge, ainsi que les directs encore en cours.

</details>

<details>
<summary><b>Peut-on reprendre une transcription interrompue ?</b></summary>
<br>

Non. Chaque lancement retranscrit l'enregistrement en entier.

</details>

<details>
<summary><b>Le texte contient des erreurs</b></summary>
<br>

C'est attendu. La reconnaissance automatique bute surtout sur les noms propres, les termes techniques, les mots étrangers et les chiffres. Relisez avant de vous y fier.

</details>

<details>
<summary><b>Comment désinstaller ?</b></summary>
<br>

| | Application | Données |
|---|---|---|
| **macOS** | `video2transcript` dans Applications | `~/Library/Application Support/video2transcript` (modèle) et `~/Library/Caches/video2transcript` |
| **Windows** | le dossier `video2transcript` | `%LOCALAPPDATA%\video2transcript` (modèles, session du navigateur intégré) |

</details>

## Pour aller plus loin

<details>
<summary><b>Ligne de commande (macOS) : de la transcription au cours en PDF</b></summary>
<br>

L'application macOS repose sur un script, `video2transcript`, utilisable seul. Il fait la même transcription et sait en plus, avec [Claude Code](https://claude.com/claude-code), réécrire le texte en cours structuré et le mettre en page en PDF.

```bash
git clone https://github.com/0xabde1/video2transcript.git
cd video2transcript
./install.sh                # nécessite Homebrew
```

```bash
# Transcription seule : .txt et .srt horodaté
video2transcript --transcript-only "https://…/audio.m3u8"

# Cours rédigé en PDF, depuis un flux, un fichier ou une transcription
video2transcript cours.mp4 -c "Droit international privé, M1"
```

| Étape | Outil | Où |
|---|---|---|
| Récupération du son | ffmpeg, précédé de yt-dlp pour YouTube | en local |
| Transcription | whisper.cpp, modèle `large-v3-turbo` | en local |
| Rédaction du cours | Claude Code (`claude -p`) | le texte est envoyé à Anthropic |
| Mise en page et PDF | Chrome en mode headless | en local |

Les deux dernières étapes demandent Claude Code connecté et Google Chrome. Chaque étape est mise en cache : relancer la même commande reprend là où elle s'était arrêtée. `video2transcript --help` détaille les options, `video2transcript --doctor` vérifie l'installation.

</details>

<details>
<summary><b>Compiler depuis les sources</b></summary>
<br>

**macOS**, avec les Xcode Command Line Tools et `cmake` :

```bash
./app/fetch-tools.sh        # ffmpeg, whisper-cli compilé, yt-dlp et QuickJS, en binaires universels
./app/build.sh --install
```

**Windows**, avec le [SDK .NET 8](https://dotnet.microsoft.com/download/dotnet/8.0) :

```powershell
dotnet publish windows/video2transcript.csproj -c Release -o dist/video2transcript
```

Placez ensuite `ffmpeg.exe`, `ffprobe.exe`, `whisper-cli.exe` et les DLL de whisper.cpp, `yt-dlp.exe` et `qjs.exe` (QuickJS-NG) dans `dist/video2transcript/tools`. Le fichier [`build.yml`](.github/workflows/build.yml) le fait automatiquement et fixe les versions utilisées.

</details>

<details>
<summary><b>Organisation du dépôt et tests</b></summary>
<br>

| Chemin | Contenu |
|---|---|
| `app/` | Application macOS (SwiftUI) : interface, navigateur intégré, préparation des outils embarqués |
| `windows/` | Application Windows (C#, WPF, WebView2) |
| `video2transcript` | Script principal : téléchargement, transcription, rédaction, PDF |
| `install.sh` | Installateur des dépendances macOS |
| `.github/workflows/build.yml` | Compilation, tests et publication |

À chaque poussée, l'application Windows est compilée puis vérifiée sans écran : capture de tous ses écrans, transcription réelle d'un court extrait, repérage du son sur une page de démonstration publique, transcription d'une vidéo YouTube, mise à jour d'une installation depuis une archive servie en local. Une étiquette `v*` compile aussi l'application macOS et publie les deux archives.

</details>

## Bon à savoir

- **Usage personnel.** Un cours enregistré appartient à son enseignant ou à son établissement. L'outil sert à travailler ses propres cours, pas à les rediffuser.
- **Aucun contournement.** Seuls les flux que la page lit déjà en clair sont récupérables. Pour YouTube, respectez les conditions d'utilisation de la plateforme et les droits des auteurs.
- **Licence.** Le code de ce dépôt est sous licence [MIT](LICENSE).
- **Composants tiers.** Les deux applications embarquent [FFmpeg](https://ffmpeg.org), [whisper.cpp](https://github.com/ggml-org/whisper.cpp) (MIT), [yt-dlp](https://github.com/yt-dlp/yt-dlp) (Unlicense) et [QuickJS-NG](https://github.com/quickjs-ng/quickjs) (MIT). FFmpeg provient, sans modification, de [BtbN](https://github.com/BtbN/FFmpeg-Builds) sous Windows (LGPL) et d'[ffmpeg-static](https://github.com/eugeneware/ffmpeg-static) sous macOS (GPL v3) ; le détail figure dans le fichier `LICENSES.txt` du dossier `tools`. Les modèles Whisper sont publiés par OpenAI sous licence MIT.
