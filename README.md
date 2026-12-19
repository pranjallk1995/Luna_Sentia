# Luna Sentia

![Docker required](https://img.shields.io/badge/Docker-required-2496ED?logo=docker&logoColor=white)
![Ollama included](https://img.shields.io/badge/Ollama-included-111111?logo=ollama&logoColor=white)
![PostgreSQL included](https://img.shields.io/badge/PostgreSQL-included-4169E1?logo=postgresql&logoColor=white)
![Neo4j included](https://img.shields.io/badge/Neo4j-included-4581C3?logo=neo4j&logoColor=white)
![NVIDIA GPU optional](https://img.shields.io/badge/NVIDIA_GPU-optional-76B900?logo=nvidia&logoColor=white)
![Status: v1.9](https://img.shields.io/badge/Status-v1.9-2EA043)

**The shared base every Luna app runs on:** one database and one graph, the local models, a single Google sign-in, and the private
network the apps share. Start Sentia and any Luna app you clone beside it with one command.

<p align="center">
  <a href="monitor/app/static/showcase/luna-sentia-showcase.mp4"><img src="assets/luna-sentia-showcase.webp" alt="The owner's home and users page (accounts blurred), the model monitor live and over time, then the shared Neo4j graph and Adminer behind the sign-on width="900"></a>
</p>

<p align="center"><em>Signing in, adding a person, hiding an app, approving an assistant, then the model monitor. Select it for the sharper video.</em></p>

<p align="center">
  <a href="assets/luna-sh-demo.mp4"><img src="assets/luna-sh-demo.webp" alt="A terminal running luna.sh: starting Sentia and every app, showing one app's containers, stopping and starting Lumia alone, listing every app's containers, then watching Lumia while a saved file syncs and restarts its UI" width="900"></a>
</p>

<p align="center"><em><code>luna.sh</code>: starting everything, one app's status, stopping and starting one app, then
<code>--watch</code> while a saved file reloads it. Select it for the sharper video.</em></p>

## What it provides

- **PostgreSQL 17 + pgvector:** one server, with a separate role and database for each app, and a separate space for
  each person in it.
- **A Neo4j 5 graph** for the apps that keep linked facts: Luna Lexia's documents, every transaction linked to who
  it was with and every lab result to its test. Each app signs in as its own user; browse it in Neo4j Browser.
- **Ollama and its models**, behind a **model monitor** that times every call, samples the GPU, and keeps the chat
  model resident.
- **An image model** (Qwen-Image 2.1) that takes turns with Ollama on the GPU.
- **Single sign-on:** one Google sign-in opens every app. The owner adds people, and hides apps from them, at `/admin`.
- **`luna.sh`**, which starts Sentia, waits until it is healthy, then starts every app you cloned.
- **Adminer** for browsing the databases, **Neo4j Browser** for the graph, and an MCP server so your assistant can read the GPU and model calls.

## The Luna apps

![Luna ecosystem architecture](assets/luna-ecosystem.svg)

| App | What it is |
| --- | --- |
| [Luna Unia](https://github.com/pranjallk1995/Luna_Unia) | The home page: every app, whether it is running, one click in |
| [Luna Visia](https://github.com/pranjallk1995/Luna_Visia) | Images, captioned and tagged; stores the other apps' pictures (orange lines) |
| [Luna Lexia](https://github.com/pranjallk1995/Luna_Lexia) | Documents, read into structured details; lab reports for Vita (rose line) |
| [Luna Vita](https://github.com/pranjallk1995/Luna_Vita) | Food, water, workouts, body measurements and lab reports |
| [Luna Vibia](https://github.com/pranjallk1995/Luna_Vibia) | Music, listened to and searchable; the lights follow it (purple line) |
| [Luna Lumia](https://github.com/pranjallk1995/Luna_Lumia) | Smart lights and PC RGB |
| [Luna Fiora](https://github.com/pranjallk1995/Luna_Fiora) | Personal finance (early access); grey dashed lines are planned links |
| [Luna Scientia](https://github.com/pranjallk1995/Luna_Scientia) | Chapters and summaries of AI conversations, searchable by meaning, plus notes and a scientific calculator |
| [Luna Socia](https://github.com/pranjallk1995/Luna_Socia) | The owner's chat with Luna, who uses the other apps' tools (green line) |

Each app (Socia aside) is a React UI plus an MCP server your AI assistant can connect to. Which app uses which model
is in [Models](https://github.com/pranjallk1995/Luna_Sentia/wiki/Architecture#models).

## Quickstart

Clone Sentia and the apps you want into one folder. On one machine you need no `.env`:

```sh
mkdir Luna && cd Luna
git clone https://github.com/pranjallk1995/Luna_Sentia.git
git clone https://github.com/pranjallk1995/Luna_Visia.git        # and any other Luna_<App> you want
./Luna_Sentia/luna.sh start
```

The first start downloads the images and models: about 70 GB with every app, of which the image model is 31 GB
(about 39 GB without it; see
[How much a fresh start downloads](https://github.com/pranjallk1995/Luna_Sentia/wiki/Getting-Started#how-much-a-fresh-start-downloads)).
Keep 120 GB or more free. Then open Unia at <http://localhost:42069>, or an app at its port,
and sign in as the owner with one click. The default model needs an NVIDIA GPU with 8 GB of VRAM. Without one, luna.sh runs Ollama on the CPU and leaves the image model off; see
[CPU fallback](https://github.com/pranjallk1995/Luna_Sentia/wiki/Operations#cpu-fallback).

| To | Run |
| --- | --- |
| Start only some apps | `./Luna_Sentia/luna.sh start visia vita` |
| Run your local code changes | `./Luna_Sentia/luna.sh start --build` |
| Sync source changes into the running apps | `./Luna_Sentia/luna.sh start --watch` |
| See versions (running here, and the latest release on GitHub) or stop the containers | `./Luna_Sentia/luna.sh status [app]`, `./Luna_Sentia/luna.sh stop [app]` |
| Update to newer releases | `git pull` in each folder, then `start` again |

Before giving Luna a public address, set each stack's secrets in its `.env` (see each `.env.example`); `start`
refuses a public address that still uses a localhost default. Details are in
[Start everything](https://github.com/pranjallk1995/Luna_Sentia/wiki/Getting-Started#start-everything).

## Ports

Every port is on `127.0.0.1`; a tunnel routes a public hostname to it.

| | Fiora | Lexia | Lumia | Socia | Vibia | Visia | Vita | Scientia | Unia |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| UI | 18500 | 18501 | 18502 | 18503 | 18504 | 18505 | 18506 | 18508 | 42069 |
| MCP | 18000 | 18001 | 18002 | | 18004 | 18005 | 18006 | 18008 | |

Sentia: Adminer 19000 (through a tunnel, for the owner only), sign-on 19001, model monitor 19002, SonarQube 19003 (through a tunnel, the owner is signed in by Luna's sign-on), Neo4j Browser 19474 (and 19687 for the
Bolt connection it opens; 19004 serves both for a tunnel, to the owner only, whom the proxy signs in to the graph), its MCP server 18003. Every app runs on Docker Swarm and is reached through Sentia's proxy on its usual port; SonarQube analyses each one nightly and on every push, and every push then deploys Sentia, and Sentia with the app, with luna.sh on a fresh runner without a GPU or a `.env`, signs in as the default owner and checks every port ([ci/run-check.sh](ci/run-check.sh)). All of them are in
[Ports](https://github.com/pranjallk1995/Luna_Sentia/wiki/Getting-Started#ports).

## Releases

Each repository's Releases page says what changed and how to upgrade. Upgrade Sentia first when an app's notes ask for
it. The latest releases:

| App | Latest release |
| --- | --- |
| [Luna Sentia](https://github.com/pranjallk1995/Luna_Sentia) | [v2.5.6](https://github.com/pranjallk1995/Luna_Sentia/releases/tag/v2.5.6) |
| [Luna Scientia](https://github.com/pranjallk1995/Luna_Scientia) | [v1.3.1](https://github.com/pranjallk1995/Luna_Scientia/releases/tag/v1.3.1) |
| [Luna Fiora](https://github.com/pranjallk1995/Luna_Fiora) | Early access: no releases yet, `latest` images from `main` |
| [Luna Lexia](https://github.com/pranjallk1995/Luna_Lexia) | [v3.0.1](https://github.com/pranjallk1995/Luna_Lexia/releases/tag/v3.0.1) |
| [Luna Lumia](https://github.com/pranjallk1995/Luna_Lumia) | [v3.6.1](https://github.com/pranjallk1995/Luna_Lumia/releases/tag/v3.6.1) |
| [Luna Socia](https://github.com/pranjallk1995/Luna_Socia) | [v3.2.6](https://github.com/pranjallk1995/Luna_Socia/releases/tag/v3.2.6) |
| [Luna Unia](https://github.com/pranjallk1995/Luna_Unia) | [v2.3.5](https://github.com/pranjallk1995/Luna_Unia/releases/tag/v2.3.5) |
| [Luna Vibia](https://github.com/pranjallk1995/Luna_Vibia) | [v2.2.3](https://github.com/pranjallk1995/Luna_Vibia/releases/tag/v2.2.3) |
| [Luna Visia](https://github.com/pranjallk1995/Luna_Visia) | [v2.3.4](https://github.com/pranjallk1995/Luna_Visia/releases/tag/v2.3.4) |
| [Luna Vita](https://github.com/pranjallk1995/Luna_Vita) | [v3.2.2](https://github.com/pranjallk1995/Luna_Vita/releases/tag/v3.2.2) |

## Documentation

Every Luna app's interface follows one shared [UI style guide](UI_STYLE_GUIDE.md), kept here.

The [wiki](https://github.com/pranjallk1995/Luna_Sentia/wiki) has the full reference:

| Page | What's in it |
| --- | --- |
| [Home](https://github.com/pranjallk1995/Luna_Sentia/wiki) | What Sentia is |
| [Getting started](https://github.com/pranjallk1995/Luna_Sentia/wiki/Getting-Started) | `luna.sh`, published images, starting Sentia alone, health checks, ports |
| [Architecture](https://github.com/pranjallk1995/Luna_Sentia/wiki/Architecture) | Models and GPU residency, changing a model, image model, model monitor, database, sign-on, users, data model |
| [Operations](https://github.com/pranjallk1995/Luna_Sentia/wiki/Operations) | CPU fallback, the database UI, backups and upkeep |
