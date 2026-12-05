# Luminum
**Autonomous Endpoint Security &amp; Management**  
by Christopher R. Curzio

## Introduction
Welcome to the Luminum project. Luminum is intended to be an open-source autonomous endpoint security and management system with a focus on security and high performance with a small overall footprint. Luminum is being developed primarily in the [Rust Programming Language](https://www.rust-lang.org/) for the endpoint clients, with the server components utilizing a combination of [Perl](https://www.perl.org/) and [PHP](https://www.php.net/) running atop [nginx](https://nginx.org/).

## Capabilities
Keep in mind that Luminum is still in early development, so its current functionality and capabilities are somewhat limited. But the goal is to provide a range of extensible endpoint security and management functionality through the base server/client software plus modular components called Lumys.

#### Core features:
- **Rapid Data Retrieval:** Luminum allows administrators and users to quickly pull information from endpoints simply by constructing queries through an easy-to-use sensor selection and drag-and-drop interface. You ask the environment for the information you want, and any endpoints with relevent information will answer your questions.
- **Action Deployment:** Use the answers provided by endpoints to generate specific targeting for packages. Want to deploy a package to all machines running a specific operating system with a specific piece of software installed? Ask the environment for those conditions then target the result set with your package. Luminum handles the rest. Want to schedule those actions to run at regular intervals? You can do that too.
- **Custom Sensors:** Many environments will have custom requirements for the types of information they need to get from their endpoints. Out-of-the-box sensors are great, but Luminum also allows you to create your own sensors as well.
- **Web Interface:** Luminum Server provides an intuitive web interface for endpoint and server data retrieval, configuration, and management. 

#### The current planned Lumy modules include:
- **Query\*:** The core module of the system which allows administrators and users to retrieve data from endpoints
- **Convey\*:** Automatically publish query result data in specified intervals to various logging, reporting, and communication systems
- **Security:** Endpoint security management including firewall configuration, IDS/IPS, IoCs, etc.
- **Delivery:** Deploys applications to endpoints and provides application installation management
- **Discovery:** Performs network scanning from the server as well as endpoints to discover devices and services
- **Efficiency:** Analyzes and logs various aspects of endpoint performance
- **Integrity:** Provides file integrity monitoring on endpoints
- **Inventory:** Allows administrators to compile a full inventory of both network-connected devices as well as software installed on those devices
- **Policy:** Enforcement of endpoint security and system management policies.
- **Notify:** Provides pop-up alerts to users with customizable notifications
- **Advisory:** Security incident and vulnerability information feeds
- **Mobility:** Mobile device support

<sub>* Indicates a core module that is always installed</sub>
<br>
 
<br>

The server package is supported primarily under Debian Linux, however I am exploring support for additional distributions as well. I am also strongly considering creating a Docker container for the server-side application. The endpoint clients will run on a range of operating systems and platforms including Linux (Debian, CentOS/Red Hat, Slackware, etc.), macOS, and Windows. I'm tentatively looking at supporting OpenBSD and FreeBSD as well, though I have far less BSD experience (limited to FreeBSD) than Linux/Mac/Windows. Solaris support is planned for the longer term. AIX support is also being considered  (eventually probably possibly maybe hopefully) depending on the availability of a development environment, because AIX is getting left behind when it comes to security. 

For environments with segregated networks, a Luminum Page Server can be set up as a single-point relay which caches packages and proxies communication between networks, eliminating the need for bulding separate discrete Luminum deployments.

## Development
Right now I'm working on this thing by myself, but I certainly welcome community support from anyone who wants to chip in. (Feel free to review the [To-Do List](https://github.com/ccurzio/Luminum/blob/main/ToDo.md) if you're wondering about the project's current development status.) There's no real timeline or roadmap beyond what's included here, however the goal is to provide a secure, complete, lightweight, and robust endpoint security and management solution that can scale from the smallest home networks up to the largest enterprise networks. 

NOTE: For the first two years of Luminum's development, it was entirely me manually plugging away at code. Recently however, as this is such an enormous undertaking for one person to do in their free time I have since begun employing the use of AI to assist in development. Please note however that its usage is by way of a local/offline AI system; I won't be stealing anyone's drinking water or robbing communities of real estate to subsidize Luminum's development. I am and always have been a strong proponent of running as much in the way of software and services locally and independently as possible.

## ScreenShots
- <a href="https://github.com/ccurzio/Luminum/blob/main/screenshots/clientstatus.png?raw=true">Client Status</a>
- <a href="https://github.com/ccurzio/Luminum/blob/main/screenshots/querybuilder.png?raw=true">Query Builder</a>
- <a href="https://github.com/ccurzio/Luminum/blob/main/screenshots/sensors.png?raw=true">Sensors</a>
- <a href="https://github.com/ccurzio/Luminum/blob/main/screenshots/editsensor.png?raw=true">Edit Sensor</a>

## About
- **Luminum:** The name comes from both the chemical element Aluminum (Al): a metal that is both strong and lightweight - both of which Luminum aims to be, as well as the concept of shining light into dark areas, or to "illuminate." Which is always what decent technology teams should want to do with their infrastructure. 
- **ccurzio:** My name is Christopher Curzio. I'm originally from New York City, but I currently live in the Atlanta area. I've been an information security engineer for more than 25 years. I love my current job and I bang on computer machines in a security capacity for a great little company you may have heard of called American Express. However please note that *neither American Express nor any of its subsidiaries is affiliated with the Luminum project in any way, shape, or form.* I develop Luminum entirely in my free time using my own personal equipment. Lord knows I have more than enough in the way of computers and network gear to handle it. I'm a Mac guy for my day-to-day, but when it comes to servers I'm first and foremost a Slackware Linux guy - though I have warmed quite a lot to Debian over the past few years. My top-shelf development accomplishment has been the creation of a fully realized home automation/security/monitoring/management system which I started writing in 2001, developed completely independently of any "smart home" software that existed at the time. I also code stuff for iOS. (Are you a film photographer by any chance? Maybe check out [MetaLog](https://apps.apple.com/us/app/metalog/id1475309518) if you're so inclined.)
