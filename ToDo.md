# Luminum Development To-Do List
In order to be accountable to the community - but more importantly to myself - I figured it would be a good idea to create a to-do list for the project as a quick reference for what's being worked on, what's been accomplished, and what still needs doing. 

## Server Installation

### First-Run Setup
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |Setup Utility (Text)        |Create plain text step-by-step setup wizard to run when first installed                 |
|&#10003;|**Completed**  |Setup Utility (ncurses)     |Create ncurses step-by-step setup wizard to run when first installed                    |
|&#10003;|**Completed**  |Language Support            |Multiple language support for the Setup Utility                                         |
|&#10003;|**Completed**  |German Setup Text           |Setup Utility text translated to German                                                 |
|&#10003;|**Completed**  |Italian Setup Text          |Setup Utility text translated to Italian                                                |
|&#10003;|**Completed**  |French Setup Text           |Setup Utility text translated to French                                                 |
|&#10003;|**Completed**  |Spanish Setup Text          |Setup Utility text translated to Spanish                                                |
| --     |Not Started    |OS User Accounts            |Automatically create necessary OS service accounts for Luminum Server                   |
|&#10003;|**Completed**  |Detect Installation         |Routines to detect a current existing Luminum Server configuration                      |
|&#10003;|**Completed**  |Configuration Import        |Routines to import an existing config on first setup                                    |
|&#10003;|**Completed**  |Certificate Setup           |Routines to create or import server certificates                                        |
|&#10003;|**Completed**  |Key Setup                   |Routines to create or import public/private keys                                        |
|&#10003;|**Completed**  |Database Setup              |Automatically configure the database software and set root password                     |
|&#10003;|**Completed**  |Database Structure          |Automatically create Luminum Server databases and tables                                |
|&#10003;|**Completed**  |Database User Accounts      |Automatically create database user accounts with permissions                            |
|&#10003;|**Completed**  |nginx Configuration         |Routines to automatically configure the nginx webserver software for Luminum            |
|&#10003;|**Completed**  |PHP Configuration           |Routines to automatically configure PHP and associated nginx support                    |
| --     |Not Started    |Page Server Configuration   |Configuration options and routines specific to creating a Luminum Page Server           |
| --     |Not Started    |Failover Configuration      |Support for high availability server clustering                                         |


### Debian Support
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#9654; |*In Progress*  |Dependency Checking         |Validate that the system has all required dependencies installed                        |
|&#9654; |*In Progress*  |Pre-Install                 |Create package script to run on package installation prior to copying files into place  |
|&#9654; |*In Progress*  |Post-Install                |Create package script to run on package installation after copying files into place     |
| --     |Not Started    |Server Package              |Create .deb installation package for Luminum Server                                     |
| --     |Not Started    |Core Content Package        |Create .deb installation package for Luminum Core Content                               |


### Ubuntu Support
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Dependency Checking         |Validate that the system has all required dependencies installed                        |
| --     |Not Started    |Pre-Install                 |Create package script to run on package installation prior to copying files into place  |
| --     |Not Started    |Post-Install                |Create package script to run on package installation after copying files into place     |
| --     |Not Started    |Server Package              |Create .deb installation package for Luminum Server                                     |
| --     |Not Started    |Core Content Package        |Create .deb installation package for Luminum Core Content                               |


### RHEL Support
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Dependency Checking         |Validate that the system has all required dependencies installed                        |
| --     |Not Started    |Pre-Install                 |Create package script to run on package installation prior to copying files into place  |
| --     |Not Started    |Post-Install                |Create package script to run on package installation after copying files into place     |
| --     |Not Started    |Server Package              |Create .rpm installation package for Luminum Server                                     |
| --     |Not Started    |Core Content Package        |Create .rpm installation package for Luminum Core Content                               |


### CentOS Support
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Dependency Checking         |Validate that the system has all required dependencies installed                        |
| --     |Not Started    |Pre-Install                 |Create package script to run on package installation prior to copying files into place  |
| --     |Not Started    |Post-Install                |Create package script to run on package installation after copying files into place     |
| --     |Not Started    |Create Server Package       |Create .rpm installation package for Luminum Server                                     |
| --     |Not Started    |Core Content Package        |Create .rpm installation package for Luminum Core Content                               |


### Slackware Support
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Dependency Checking         |Validate that the system has all required dependencies installed                        |
| --     |Not Started    |Post-Install                |Create package script to run on package installation after copying files into place     |
| --     |Not Started    |Create Server Package       |Create .txz installation package for Luminum Server                                     |
| --     |Not Started    |Core Content Package        |Create .txz installation package for Luminum Core Content                               |


### Virtual Appliances
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Proxmox                     |Luminum Server virtual machine for Proxmox                                              |
| --     |Not Started    |VirtualBox                  |Luminum Server virtual machine for VirtualBox                                           |
| --     |Not Started    |VMWare                      |Luminum Server virtual machine for VMWare                                               |


### Docker
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Create Image                |Create Luminum Server Docker image                                                      |
| --     |Not Started    |Setup Scripts               |Create scripts supporting the installation of a Luminum Server Docker image             |

<br>
<br>

## Server System
  
### Configuration
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |Parameter Functions         |Create functions to set server configuration parameters                                 |
|&#10003;|**Completed**  |DB Configuration Values     |Create key/value pairs for storing primary configuration options in the database        |
|&#10003;|**Completed**  |File Configuration Values   |Create key/value pairs for storing base configuration options in a config file          |
|&#10003;|**Completed**  |Configuration Export        |Routines to export and save the server configuration                                    |
| --     |Not Started    |System Permissions          |Create permissions structure defining user access to functions and features             |

<ul>
<li>
  
#### Primary Configuration Options/Values
|        |Status         |Key            |Default Value    |Description                                                                             |
|--------|---------------|---------------|-----------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |SID            |                 |The unique Luminum Server ID                                                            |
|&#10003;|**Completed**  |SKEY           |                 |The server key used by clients to verify association                                    |
|&#10003;|**Completed**  |SSLCERT        |                 |Path to the SSL Certificate to be used by Luminum Server                                |
|&#10003;|**Completed**  |SSLPRVKEY      |                 |Path to the private key associated with SSLCERT                                         |
|&#10003;|**Completed**  |SSLPUBKEY      |                 |Path to the public key associated with SSLCERT                                          |
|&#10003;|**Completed**  |SHOST          |                 |The server's fully-qualified domain name                                                |
|&#10003;|**Completed**  |INSTALLDATE    |                 |Date and time Luminum Server was installed                                              |
| --     |Not Started    |PRIMARY        |                 |Config definition for the primary Luminum server                                        |
| --     |Not Started    |SECONDARY      |None             |Config definition for the secondary Luminum server                                      |
| --     |Not Started    |TERTIARY       |None             |Config definition for the tertiary Luminum server                                       |
|&#9654; |*In Progress*  |PNETCHECK      |ams-as3333-3     |Config definition for the primary host for internet connectivity checking               |
|&#9654; |*In Progress*  |SNETCHECK      |fra-as203329     |Config definition for the secondary host for internet connectivity checking             |
|&#10003;|**Completed**  |ENLUMYS        |                 |A comma-separated list of currently enabled Lumys                                       |
|&#10003;|**Completed**  |TARGETCONF     |Enabled          |Action confirmation based on the number of targeted endpoints                           |
|&#10003;|**Completed**  |TCONFTHRESHOLD |250              |Number of targeted endpoints to trigger action confirmation                             |
|&#10003;|**Completed**  |ENDPOINTCOMM   |mqtt             |Method used by the server and clients to communicate                                    |
|&#10003;|**Completed**  |CHECKININT     |5                |The interval (in minutes) at which clients will check in                                |
|&#10003;|**Completed**  |MISSINGAFTER   |90               |Days when the system determines offline clients are missing                             |
|&#10003;|**Completed**  |UTIMEOUT       |15M              |Time a user is inactive before their session is terminated                              |
|&#10003;|**Completed**  |UTIMEOUTWARN   |Enabled          |Warn users 2 minutes before session is terminated for inactivity                        |
|&#10003;|**Completed**  |MINPASS        |8                |Minimum password character length                                                       |
|&#10003;|**Completed**  |COMPLEXPASS    |Disabled         |Enforce password complexity requirements                                                |
|&#10003;|**Completed**  |PCUPPERLOWER   |Disabled         |Upper/Lowercase letters required in passwords                                           |
|&#10003;|**Completed**  |PCLETNUM       |Disabled         |Letters/Numbers required in passwords                                                   |
|&#10003;|**Completed**  |PCSPECIAL      |Disabled         |Special characters required in passwords                                                |
|&#10003;|**Completed**  |2FA            |Optional         |Two-Factor Authentication policy for user accounts                                      |
|&#10003;|**Completed**  |PASSKEYS       |Disabled         |PassKey Support                                                                         |
|&#10003;|**Completed**  |USERLOGGING    |Disabled         |Account-specific server logging                                                         |
|&#10003;|**Completed**  |SENREVS        |5                |Maximum revision history for sensors                                                    |
|&#10003;|**Completed**  |PKGREVS        |5                |Maximum revision history for packages                                                   |
| --     |Not Started    |UNSIGNEDLUMYS  |Disabled         |Allow Unsigned Lumys                                                                    |
</li>

<li>
  
#### Base Configuration Options/Values
|        |Status         |Key            |Default Value              |Description                                                                      |
|--------|---------------|---------------|---------------------------|---------------------------------------------------------------------------------|
|&#10003;|**Completed**  |SID            |                           |The unique Luminum Server ID                                                     |
|&#10003;|**Completed**  |SVRPATH        |/opt/Luminum/LuminumServer |The installation path for Luminum Server                                         |
|&#10003;|**Completed**  |DBPASS         |                           |The password for the "Luminum" database account                                  |
|&#10003;|**Completed**  |LADDR          |                           |The IP address to be used by the network listener                                |
|&#10003;|**Completed**  |LPORT          |10465                      |Port number for the network listener                                             |
| --     |Not Started    |MPORT          |8883                       |Port number for the MQTT Control Channel                                         |
| --     |Not Started    |IPORT          |10704                      |Port number for the Client Data Channel                                          |
| --     |Not Started    |PPORT          |10464                      |Port number for the P2P Data Channel                                             |
| --     |Not Started    |DCPORT         |10550                      |Port number for Client Direct Connect                                            |
|&#10003;|**Completed**  |WADDR          |                           |The IP address to be used by the HTTPS Web Console                               |
|&#10003;|**Completed**  |WPORT          |443                        |Port number for access to the HTTPS Web Console                                  |

</li>

<li>
  
#### Page Server Configuration Options

TBD

</li>

<li>

#### Cluster Server Configuration Options

TBD

</li>

<!-- <li>

#### Licensing
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |License Key Generation      |Routines to generate Luminum Server license keys                                        |
| --     |Not Started    |Lumy License Generation     |Routines to generate Lumy module license keys                                           |
| --     |Not Started    |License Installation        |Server mechanisms to accept and install Luminum Server licenses                         |
| --     |Not Started    |License Validation          |Routines to validate server licensing with Luminum, LLC                                 |
| --     |Not Started    |Lumy License Validation     |Routines to validate Lumy module licensing with Luminum, LLC                            |
| --     |Not Started    |Expiration Processing       |Routines to lock/downgrade Luminum Server when license expires                          |
| --     |Not Started    |Draft Community EULA        |End-user license agreement for Luminum Server Community Edition (CE)                    |
| --     |Not Started    |Draft Commercial EULA       |End-user license agreement for Luminum Server Enterprise                                |

</li>
-->

</ul>

### Server Health
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Luminum Protection          |Periodic scanning to detect changes to critical Luminum Server files                    |
| --     |Not Started    |Kernel Protection           |Periodic scanning to detect changes to the system kernel                                |
| --     |Not Started    |Service Validation          |Periodic scanning to ensure all necessary/configured services are running               |
| --     |Not Started    |Disk Checking               |Periodic checking for available disk space                                              |
| --     |Not Started    |CPU Checking                |Periodic checking for extended high CPU utilization                                     |
| --     |Not Started    |Memory Checking             |Periodic checking for extended high memory utilization                                  |


### Server Security
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Luminum Server Hardening    |Routines to automatically secure the Luminum Server installation                        |
| --     |Not Started    |Server OS Hardening         |Routines to automatically secure the server operating system                            |
| --     |Not Started    |Lumy Signature Verification |Routines to validate module signatures                                                  |
|&#9654; |*In Progress*  |Input Validation            |User input validation across the complete system                                        |
|&#10003;|**Completed**  |CSRF Token                  |Token to prevent cross-site request forgery vulnerabilities                             |


### Communication
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |MQTT Comms                  |Setup and configuration of the MQTT messaging channel                                   |
|&#9654; |*In Progress*  |Direct Connect Comms        |Setup and configuration of the direct client<->server messaging channel                 |
|&#9654; |*In Progress*  |P2P Comms                   |Setup and configuration of the peer-to-peer file transfer channel
|&#10003;|**Completed**  |Message Format              |Develop the specific formatting for client and server messages                          |
|&#10003;|**Completed**  |Message Validation          |Validity checking of client/server messages based on signature verification             |
|&#10003;|**Completed**  |Message Decryption          |Decrypt received messages that arrive encrypted                                         |
|&#10003;|**Completed**  |Query Format                |Develop the specific format of server-actionable user information queries               |


### Broker Process
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |Network Listener            |The actual process that opens on a secure network interface to listen for connections   |
|&#10003;|**Completed**  |Message Handling            |Routines that parse messages from the server and/or endpoints                           |
|&#10003;|**Completed**  |Lumy Scanning               |Include Lumys based on enabled/disabled state in configuration and file include presence|
|&#10003;|**Completed**  |Client Onboarding           |Processing for newly-added clients on first report to the server                        |
|&#10003;|**Completed**  |Client Deactivation         |Processing the removal of clients from the server                                       |
|&#10003;|**Completed**  |Check-In Processing         |Handle server-side updates on regular client check-ins                                  |
|&#10003;|**Completed**  |Action Queueing             |Development of the queue structure for pending queries and actions                      |
|&#10003;|**Completed**  |Action Polling              |Development of routines that watch for and then send new queries or actions             |
| --     |Not Started    |Update Management           |Routines to manage Luminum core patching and updates                                    |
| --     |Not Started    |Lumy Update Management      |Routines to manage Lumy patching and updates                                            |


### Logging
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Configuration Changes       |Generate log entries for changes to the system configuration                            |
| --     |Not Started    |Health Check                |Generate log entries for periodic system health checks                                  |
| --     |Not Started    |User sign-in/sign-out       |Generate log entries for instances of user login/logout                                 |
| --     |Not Started    |Invalid Credentials         |Generate log entries for failed login attempts                                          |
| --     |Not Started    |Navigation                  |Generate log entries for user page navigation                                           |
|&#9654; |*In Progress*  |Broker Information          |Generate log entries from broker processing                                             |
| --     |Not Started    |Account Modification        |Generate log entries for user account modifications                                     |
| --     |Not Started    |User Group Modifications    |Generate log entries on the creation or modification of user groups                     |
| --     |Not Started    |Computer Group Modifications|Generate log entries on the creation or modification of computer groups                 |
| --     |Not Started    |Actions                     |Generate log entries for action deployments                                             |
| --     |Not Started    |System Maintenance          |Generate log entries for system maintenance tasks                                       |
| --     |Not Started    |Create/Modify Content       |Generate log entries on the creation or modification of content and content sets        |
| --     |Not Started    |Client Management           |Generate log entries based on Client Management actions                                 |
| --     |Not Started    |Lumy Management             |Generate log entries based on Lumy Management actions                                   |


### User Management
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |User Accounts               |Create structure for storing users in the database                                      |
|&#10003;|**Completed**  |Password Hashing            |Use hashing for stored password data                                                    |
| --     |Not Started    |Enable/Disable Accounts     |Routines for administrators to lock or unlock user accounts                             |
| --     |Not Started    |Account Expiration          |Implement configuration and enforcement of expiration dates for user accounts           |
| --     |Not Started    |Password Change Intervals   |Implement regular forced password change intervals for user accounts                    |
| --     |Not Started    |PassKey Support             |Implement PassKey Support for account logins                                            |
|&#9654; |*In Progress*  |Mandatory Password Change   |Server support for requiring users to change their password on login                    |


### Command-Line Tools
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |Configuration Tool          |Set server configuration parameters from the command line                               |
| --     |Not Started    |Query Builder               |Create queries and get answers from the server command line                             |
| --     |Not Started    |Package Delivery            |Deploy packages to endpoints from the server command line                               |


### API
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Processor                   |Luminum API Core                                                                        |
| --     |Not Started    |API Keys                    |Functions to create API Keys                                                            |
| --     |Not Started    |Comms Syntax                |Structures for sending and receiving data via Luminum API                               |
| --     |Not Started    |Permissions                 |Structure to define permissions for API Keys                                            |


### Investigate
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Network Quarantine Action   |Routines to isolate endpoints from the larger network                                   |
| --     |Not Started    |User Lockout Action         |Routines to lock users out of endpoints for forensics analysis                          |
| --     |Not Started    |IoC Integration             |Implementation for importing YAML to scan and detect for IoCs                           |
| --     |Not Started    |Real-Time Shell (Full)      |Offers full system-level remote shell access to endpoints                               |
| --     |Not Started    |Real-Time Shell (Limited)   |Offers a limited logged remote shell on endpoints                                       |


### Content

<ul>
<li>

#### Content Sets
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |Content Set Records         |Create structure for recording content sets in the database                             |
|&#10003;|**Completed**  |Content Set Management      |Routines for adding/modifying/deleting content sets                                     |
|&#10003;|**Completed**  |Category Management         |Routines to manage categories for content sets                                          |
</li>

<li>

#### Sensors
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |Database Sensor Storage     |Create structure for storing sensors in the database                                    |
|&#10003;|**Completed**  |Sensor Management           |Routines for adding/modifying/deleting sensors                                          |
|&#10003;|**Completed**  |Revision Control            |Routines to manage and view previous versions of sensors                                |
</li>

<li>

#### Packages
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |Database Package Storage    |Create structure for storing packages in the database                                   |
|&#9654; |*In Progress*  |Filesystem Package Storage  |Create structure for storing and referencing package files                              |
| --     |Not Started    |Package Management          |Routines for adding/modifying/deleting packages                                         |
| --     |Not Started    |Revision Control            |Routines to manage and view previous versions of packages                               |
</li>
</ul>

### Modules

<ul>
<li>

#### Delivery
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Include File                |Create module include for broker process to attach the Delivery Lumy                    |
| --     |Not Started    |Database Structure          |Create and grant permissions to Delivery-specific databases and tables                  |
| --     |Not Started    |Profiles                    |Establish configuration profiles for Delivery deployments                               |
</li>

<li>

#### Discovery
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Include File                |Create module include for broker process to attach the Discovery Lumy                   |
| --     |Not Started    |Database Structure          |Create and grant permissions to Discovery-specific databases and tables                 |
| --     |Not Started    |Profiles                    |Establish configuration profiles for Discovery deployments                              |
</li>

<li>

#### Efficiency
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Include File                |Create module include for broker process to attach the Efficiency Lumy                  |
| --     |Not Started    |Database Structure          |Create and grant permissions to Efficiency-specific databases and tables                |
| --     |Not Started    |Profiles                    |Establish configuration profiles for Efficiency deployments                             |
</li>

<li>

#### Integrity
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#9654; |*In Progress*  |Include File                |Create module include for broker process to attach the Integrity Lumy                   |
| --     |Not Started    |Database Structure          |Create and grant permissions to Integrity-specific databases and tables                 |
| --     |Not Started    |Profiles                    |Establish configuration profiles for Integrity deployments                              |

</li>

<li>
  
#### Inventory
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Include File                |Create module include for broker process to attach the Inventory Lumy                   |
| --     |Not Started    |Database Structure          |Create and grant permissions to Inventory-specific databases and tables                 |
| --     |Not Started    |OSQuery Integration         |Support for integrating with OSQuery                                                    |
</li>

<li>
  
#### Policy
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Include File                |Create module include for broker process to attach the Policy Lumy                      |
| --     |Not Started    |Database Structure          |Create and grant permissions to Policy-specific databases and tables                    |
| --     |Not Started    |Profiles                    |Establish configuration profiles for Policy deployments                                 |
| --     |Not Started    |Firewall Rules Store        |Create database structure for storing firewall rules on a per-machine basis             |
| --     |Not Started    |IPS/IDS Rules Store         |Create database structure for storing IPS/IDS rules on a per-machine basis              |
</li>
</ul>

<br>
<br>

## Web Console

### Core
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |Base UI Framework           |Create the consistent foundational elements for the web user interface                  |
|&#10003;|**Completed**  |Include Architecture        |Rebuild include system for user interface code block elements                           |
|&#10003;|**Completed**  |Console Header              |Dynamic UI header with logo and dropdown menus                                          |
|&#10003;|**Completed**  |Console Footer              |Dynamic UI footer with session and system information                                   |
|&#10003;|**Completed**  |Table Generation Functions  |Functions to automatically generate HTML tables on-demand                               |
|&#10003;|**Completed**  |Invalid Input Highlight     |Create stylesheet definitions highlighting fields with invalid values                   |
|&#10003;|**Completed**  |Overlay Message             |Display a forced-focus message window above a full-screen overlay                       |
|&#10003;|**Completed**  |Lumy Menus                  |Dynamically inject UI navigation header options for enabled Lumy modules                |
|&#10003;|**Completed**  |Asynchronous Content Updates|Routines to update page content without refreshing                                      |
| --     |Not Started    |Stylesheet Consolidation    |Consolidate style definitions and eliminate redundancies                                |
| --     |Not Started    |Dark Mode                   |Create a standard stylesheet for dark mode                                              |


### Session Management
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |Console Login Processing    |Present a login screen and start a session or reject based on credentials               |
|&#10003;|**Completed**  |Session Timeout             |Automatically terminate a user session if left inactive                                 |
|&#10003;|**Completed**  |Timeout Warning             |Display a timeout warning 2 minutes before automatic inactivity logout                  |
|&#9654; |*In Progress*  |Two-Factor Authentication   |Capture user sessions and shunt to 2FA validation on login                              |
| --     |Not Started    |Mandatory Password Change   |Capture user sessions and shunt to a change password interface on login                 |
|&#9654; |*In Progress*  |Permissions Adjustments     |Show or hide UI elements/options based on the user's access level                       |


### User Account Settings
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |Settings Interface          |Present a user interface to view/modify account details                                 |
| --     |Not Started    |Authenticator 2FA Setup     |Authenticator-based two-factor Authentication setup process for users                   |
| --     |Not Started    |SMS 2FA Setup               |SMS-based two-factor Authentication setup process for users                             |
| --     |Not Started    |Email 2FA Setup             |Email-based two-factor Authentication setup process for users                           |
| --     |Not Started    |PassKey 2FA Setup           |PassKey setup process for users                                                         |
| --     |Not Started    |Password Change             |Implement functions for user-initiated change of password                               |
| --     |Not Started    |Timezone Select             |Implement functions for per-user timezone configuration                                 |


### User Preferences
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Preferences Interface       |Present a user interface to view/modify account preferences                             |
| --     |Not Started    |Dark Mode                   |Routines allowing users to switch the UI appearance to a dark version                   |
| --     |Not Started    |Date Format Support         |Routines to display date/time stamps in the user's preferred format                     |
| --     |Not Started    |Timezone Support            |Implement system-wide routines to display the time in the user's timezone               |
| --     |Not Started    |QuickQuery Support          |Allows users to save queries for quick access from the home dashboard                   |


### Administration
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |Client Status               |User interface to view/filter and take action against checked-in clients                |
|&#9654; |*In Progress*  |Missing Clients             |User interface allowing administrators to manage missing clients                        |
|&#10003;|**Completed**  |Scheduled Actions           |Presents a table displaying information about current scheduled actions                 |
|&#10003;|**Completed**  |Action History              |Presents a table displaying information about past actions                              |
| --     |Not Started    |Computer Groups             |Presents a table displaying information about all computer groups                       |
| --     |Not Started    |Storage Configuration       |User interface allowing administrators to manage storage targets                        |


### Content
<ul>
<li>
  
#### Content Sets
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |Content Sets                |Presents a table displaying information about system content sets                       |
|&#10003;|**Completed**  |Create Content Set          |User interface to create content sets                                                   |
|&#10003;|**Completed**  |Edit Content Set            |User interface to edit an existing content set                                          |
|&#10003;|**Completed**  |Delete Content Set          |User interface to delete content sets, moving their packages and sensors to defaults    |
</li>

<li>

#### Sensors
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |Sensor List                 |Presents a table displaying information about all available sensors                     |
|&#10003;|**Completed**  |Create Sensor               |User interface to create sensors                                                        |
|&#10003;|**Completed**  |New Sensor Column Config    |Form elements for splitting sensor output into table columns                            |
|&#10003;|**Completed**  |Edit Sensor                 |User interface to edit an existing sensor                                               |
|&#10003;|**Completed**  |Linux Sensor Code Editor    |Browser-based editor with syntax highlighting for languages under Linux                 |
|&#10003;|**Completed**  |macOS Sensor Code Editor    |Browser-based editor with syntax highlighting for languages under macOS                 |
|&#10003;|**Completed**  |Windows Sensor Code Editor  |Browser-based editor with syntax highlighting for languages under Windows               |
</li>

<li>

#### Packages
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |Package List                |Presents a table displaying information about all available packages                    |
|&#9654; |*In Progress*  |Create Package              |User interface to create packages                                                       |
| --     |Not Started    |Edit Package                |User interface to edit an existing package                                              |
</li>
</ul>

### System

<ul>
<li>

#### Information
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Home Dashboard              |Customizable default home page with systen overview and information                     |
|&#10003;|**Completed**  |Luminum Information         |User interface to display general Luminum server information                            |
|&#10003;|**Completed**  |CPU Information             |User interface to display server CPU information                                        |
|&#10003;|**Completed**  |CPU Utilization             |Rolling line graph showing server CPU usage over the last 4 hours                       |
|&#10003;|**Completed**  |Storage Information         |User interface to display server disk information                                       |
|&#10003;|**Completed**  |Memory Information          |User interface to display server memory information                                     |
|&#10003;|**Completed**  |Device Information          |User interface to display server connected device information                           |
|&#9654; |*In Progress*  |Network Information         |User interface to display server network interface information                          |
|&#10003;|**Completed**  |User Accounts               |Presents a table displaying information about all user accounts                         |
</li>

<li>

#### Configuration
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |User Management             |User interface for administrators to create/modify user accounts                        |
| --     |Not Started    |User Group Management       |User interface for administrators to create/modify user account groups                  |
|&#9654; |*In Progress*  |General Settings            |User interface for administrators to view/modify general Luminum settings               |
|&#9654; |*In Progress*  |Endpoint Settings           |User interface for administrators to view/modify endpoint settings                      |
|&#9654; |*In Progress*  |Content Settings            |User interface for administrators to view/modify content settings                       |
|&#9654; |*In Progress*  |Server Settings             |User interface for administrators to view/modify Luminum Server settings                 |
| --     |Not Started    |Log Settings                |User interface for administrators to configure system logging                           |
| --     |Not Started    |SMTP Settings               |User interface for administrators to configure SMTP servers and settings                |
| --     |Not Started    |Encryption Settings         |User interface for administrators to configure encryption settings                      |
| --     |Not Started    |API Settings                |User interface for administrators to configure Luminum API settings                     |
| --     |Not Started    |Export Settings             |User interface for administrators to export Luminum configuration settings              |
|&#10003;|**Completed**  |User Login Settings         |User interface for administrators to view/modify user login settings                    |
|&#10003;|**Completed**  |Networking Settings         |User interface for administrators to view/modify server network settings                |
|&#10003;|**Completed**  |Connectivity Status         |Display user interface elements to reflect network connectivity status                  |
| --     |Not Started    |Certificate Settings        |User interface for administrators to view/modify server certificate settings            |
| --     |Not Started    |Authentication Settings     |User interface for administrators to view/modify account authentication settings        |
| --     |Not Started    |Client Management           |User interface for administrators to manage Luminum client software                     |
| --     |Not Started    |Lumy Management             |User interface for administrators to manage Lumy modules                                |
</li>

<li>

#### Maintenance
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Diagnostics Interface       |User interface for administrators to perform various system diagnostics                 |
| --     |Not Started    |Updates Interface           |User interface for administrators to manage Luminum updates                             |
| --     |Not Started    |Outage Interface            |User interface for administrators to manage scheduled/immediate downtime                |
| --     |Not Started    |OS Management               |User interface for administrators to manage the underlying Operating System             |
| --     |Not Started    |Services Interface          |User interface for administrators to manage services on the underlying OS               |
| --     |Not Started    |Log Viewer                  |User interface for administrators to view and manage various system logs                |
</li>
</ul>


### Investigate
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#9654; |*In Progress*  |Session Configuration       |User interface for creating an Investigate session                                      |
| --     |Not Started    |Real-Time Shell             |User interface for remote shell access to endpoints                                     |
| --     |Not Started    |Filesystem Browser          |User interface for browsing endpoint filesystems                                        |


### Modules 

<ul>  
<li>

#### Query
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#10003;|**Completed**  |Query Interface             |Present a dynamic user interface for users to construct queries                         |
|&#10003;|**Completed**  |Query Data Parsing          |Convert entered data in the query UI to a system-parseable query statement              |
| --     |Not Started    |Query Saving                |Routines to save a query for future use                                                 |
| --     |Not Started    |Query Loading               |Routines to load and ask saved queries                                                  |

</li>

<li>

#### Convey
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Configuration               |User interface to configure Convey sources and destinations                             |
| --     |Not Started    |SMTP Server Configuration   |Setup and configuration of SMTP servers to be used by Luminum Server                    |
| --     |Not Started    |SMTP Configuration Test     |Validate SMTP server configurations by performing connection tests                      |
</li>

<li>

#### Delivery
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Overview Interface          |Present overview information of the current status of Delivery in the environment       |
| --     |Not Started    |Profile Configuration       |User interface for administrators to create/modify Delivery profiles                    |
</li>

<li>

#### Discovery
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Overview Interface          |Present overview information of the current status of Discovery in the environment      |
| --     |Not Started    |Profile Configuration       |User interface for administrators to create/modify Discovery profiles                   |
</li>

<li>

#### Efficiency
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Overview Interface          |Present overview information of the current status of Efficiency in the environment     |
| --     |Not Started    |Profile Configuration       |User interface for administrators to create/modify Efficiency profiles                  |
</li>

<li>

#### Integrity
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Overview Interface          |Present overview information of the current status of Integrity in the environment      |
| --     |Not Started    |Profile Configuration       |User interface for administrators to create/modify Integrity profiles                   |
</li>

<li>
  
#### Inventory
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Overview Interface          |Present overview information of the current status of Inventory in the environment      |
| --     |Not Started    |Configuration               |User interface for administrators to configure Inventory                                |
</li>

<li>

#### Policy
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Overview Interface          |Present overview information of the current status of Policy in the environment         |
| --     |Not Started    |Profile Configuration       |User interface for administrators to create/modify Policy profiles                      |
</li>

<li>

#### Notify
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Overview Interface          |Present overview information of the current status of Notify in the environment         |
| --     |Not Started    |Profile Configuration       |User interface for administrators to create/modify Notify profiles                      |
</ul>


### Support

<ul>
<li>

#### Documentation
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |

</li>
</ul>


<br>
<br>

## Client Installation

### Linux Support
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#9654; |*In Progress*  |Setup Utility (Text)        |Create plaintext interface for a step-by-step setup wizard                              |
| --     |Not Started    |Setup Utility (ncurses)     |Create ncurses interface for a step-by-step setup wizard                                |
|&#9654; |*In Progress*  |Unattended Install          |Create automated process for unattended installation                                    |
|&#10003;|**Completed**  |Key Management              |Routines to create a new public/private key pair                                        |
| --     |Not Started    |x86 Client Binaries         |Create x86-compiled client binaries                                                     |
|&#9654; |*In Progress*  |x64 Client Binaries         |Create x64-compiled client binaries                                                     |
| --     |Not Started    |ARM Client Binaries         |Create ARM-compiled client binaries                                                     |


### macOS Support
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Setup Utility (GUI)         |Create grapical step-by-step setup wizard                                               |
|&#9654; |*In Progress*  |Unattended Install          |Create automated process for unattended installation                                    |
| --     |Not Started    |Key Management              |Routines to create a new public/private key pair                                        |
|&#9654; |*In Progress*  |Apple Silicon Binaries      |Create client binaries for Apple Silicon                                                |
| --     |Not Started    |Intel Binaries              |Create client binaries for Intel                                                        |
| --     |Not Started    |Universal Binaries          |Create universal client binaries                                                        |


### Windows Support
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Setup Utility (GUI)         |Create grapical step-by-step setup wizard                                               |
|&#9654; |*In Progress*  |Unattended Install          |Create automated process for unattended installation                                    |
| --     |Not Started    |Key Management              |Routines to create a new public/private key pair                                        |
| --     |Not Started    |x86 Client Binaries         |Create x86-compiled client binaries                                                     |
| --     |Not Started    |x64 Client Binaries         |Create x64-compiled client binaries                                                     |
| --     |Not Started    |ARM Client Binaries         |Create ARM-compiled client binaries                                                     |


### Debian Packaging
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#9654; |*In Progress*  |Pre-Install                 |Create package script to run on package installation prior to copying files into place  |
|&#9654; |*In Progress*  |Post-Install                |Create package script to run on package installation after copying files into place     |
| --     |Not Started    |Create x86 Package          |Create & Sign x86 .deb installation package                                             |
|&#9654; |*In Progress*  |Create x64 Package          |Create & Sign x64 .deb installation package                                             |
| --     |Not Started    |Create ARM Package          |Create & Sign ARM .deb installation package                                             |


### Ubuntu Packaging
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Pre-Install                 |Create package script to run on package installation prior to copying files into place  |
| --     |Not Started    |Post-Install                |Create package script to run on package installation after copying files into place     |
| --     |Not Started    |Create x86 Package          |Create & Sign x86 .deb installation package                                             |
| --     |Not Started    |Create x64 Package          |Create & Sign x64 .deb installation package                                             |
| --     |Not Started    |Create ARM Package          |Create & Sign ARM .deb installation package                                             | 


### RHEL Packaging
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Pre-Install                 |Create package script to run on package installation prior to copying files into place  |
| --     |Not Started    |Post-Install                |Create package script to run on package installation after copying files into place     |
| --     |Not Started    |Create x86 Package          |Create & Sign x86 .rpm installation package                                             |
| --     |Not Started    |Create x64 Package          |Create & Sign x64 .rpm installation package                                             |
| --     |Not Started    |Create ARM Package          |Create & Sign ARM .rpm installation package                                             |


### CentOS Packaging
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Pre-Install                 |Create package script to run on package installation prior to copying files into place  |
| --     |Not Started    |Post-Install                |Create package script to run on package installation after copying files into place     |
| --     |Not Started    |Create x86 Package          |Create & Sign x86 .rpm installation package                                             |
| --     |Not Started    |Create x64 Package          |Create & Sign x64 .rpm installation package                                             |
| --     |Not Started    |Create ARM Package          |Create & Sign ARM .rpm installation package                                             |


### Slackware Packaging
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Post-Install                |Create package script to run on package installation after copying files into place     |
| --     |Not Started    |Create x86 Package          |Create & Sign x86 .txz installation package                                             |
| --     |Not Started    |Create x64 Package          |Create & Sign x64 .txz installation package                                             |
| --     |Not Started    |Create ARM Package          |Create & Sign ARM .txz installation package                                             |

<br>
<br>

## Client System

### Client Security
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Luminum Client Hardening    |Routines to automatically secure the Luminum Client installation                        |
| --     |Not Started    |Lumy Signature Verification |Routines to validate module signatures                                                  |
| --     |Not Started    |Certificate Rotation        |Routines to revoke and update stored Luminum system certificates                        |


### Client Health
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Luminum Protection          |Periodic scanning to detect changes to critical Luminum Client files                    |
| --     |Not Started    |Service Validation          |Periodic scanning to ensure all necessary/configured services are running               |


### Linux Client

<ul>
<li>

#### Core
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#9654; |*In Progress*  |Main Client Process         |The primary client application process                                                  |
|&#10003;|**Completed**  |Computer ID                 |Create a method to generate a unique computer ID                                        |
|&#10003;|**Completed**  |Parameter Functions         |Create functions to set client configuration parameters                                 |
|&#10003;|**Completed**  |Config Save/Import          |Routines to save configuration and import an existing config on first setup             |
|&#10003;|**Completed**  |Service Management          |Routines to register the client as a service with the host operating system             |
| --     |Not Started    |Tamper Protection           |Configure the operating system to secure the client against user access                 |
| --     |Not Started    |Sanctioned Uninstall        |Routines to validate permission to uninstall the client against the server              |
|&#10003;|**Completed**  |Message Handling            |Routines that parse and generate client/server messages                                 |
|&#10003;|**Completed**  |Sensor Processing           |Routines to execute sensor scripts and collect the output                               |
| --     |Not Started    |Interpreter Validation      |Verification of available script interpreters                                           |
| --     |Not Started    |Package Processing          |Routines to store packages and execute embedded commands                                |
|&#10003;|**Completed**  |Message Queueing            |Development of the queue structure for pending messages                                 |
| --     |Not Started    |Message Compression         |Compress message contents before sending                                                |
|&#10003;|**Completed**  |Message Encryption          |Encrypt message contents before sending                                                 |
| --     |Not Started    |Client Update               |Create functions to download, install, and self-update the Luminum client               |

</li>
</ul>

### macOS Client

<ul>
<li>

#### Core
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#9654; |*In Progress*  |Main Client Process         |The primary client application process                                                  |
|&#10003;|**Completed**  |Computer ID                 |Create a method to generate a unique computer ID                                        |
|&#9654; |*In Progress*  |Parameter Functions         |Create functions to set client configuration parameters                                 |
| --     |Not Started    |Config Save/Import          |Routines to save configuration and import an existing config on first setup             |
| --     |Not Started    |Service Management          |Routines to register the client as a service with the host operating system             |
| --     |Not Started    |Tamper Protection           |Configure the operating system to secure the client against user access                 |
| --     |Not Started    |Sanctioned Uninstall        |Routines to validate permission to uninstall the client against the server              |
|&#9654; |*In Progress*  |Message Handling            |Routines that parse and generate client/server messages                                 |
|&#9654; |*In Progress*  |Sensor Processing           |Routines to execute sensor scripts and collect the output                               |
| --     |Not Started    |Interpreter Validation      |Verification of available script interpreters                                           |
| --     |Not Started    |Package Processing          |Routines to store packages and execute embedded commands                                |
| --     |Not Started    |Message Queueing            |Development of the queue structure for pending messages                                 |
| --     |Not Started    |Message Compression         |Compress message contents before sending                                                |
| --     |Not Started    |Message Encryption          |Encrypt message contents before sending                                                 |
| --     |Not Started    |Client Update               |Create functions to download, install, and self-update the Luminum client               |

</li>
</ul>

### Windows Client

<ul>
<li>

#### Core
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#9654; |*In Progress*  |Main Client Process         |The primary client application process                                                  |
|&#10003;|**Completed**  |Computer ID                 |Create a method to generate a unique computer ID                                        |
| --     |Not Started    |Parameter Functions         |Create functions to set client configuration parameters                                 |
| --     |Not Started    |Config Save/Import          |Routines to save configuration and import an existing config on first setup             |
| --     |Not Started    |Service Management          |Routines to register the client as a service with the host operating system             |
| --     |Not Started    |Tamper Protection           |Configure the operating system to secure the client against user access                 |
| --     |Not Started    |Sanctioned Uninstall        |Routines to validate permission to uninstall the client against the server              |
|&#9654; |*In Progress*  |Message Handling            |Routines that parse and generate client/server messages                                 |
|&#9654; |*In Progress*  |Sensor Processing           |Routines to execute sensor scripts and collect the output                               |
| --     |Not Started    |Interpreter Validation      |Verification of available script interpreters                                           |
| --     |Not Started    |Package Processing          |Routines to store packages and execute embedded commands                                |
| --     |Not Started    |Message Queueing            |Development of the queue structure for pending messages                                 |
| --     |Not Started    |Message Compression         |Compress message contents before sending                                                |
| --     |Not Started    |Message Encryption          |Encrypt message contents before sending                                                 |
| --     |Not Started    |Client Update               |Create functions to download, install, and self-update the Luminum client               |

</li>
</ul>

<br>
<br>

## Client Modules

### Query
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#9654; |*In Progress*  |Query Processing            |Accept, parse, and respond to server-initiated queries                                  |

<ul>
<li>

#### Linux
</li>

<li>

#### macOS
</li>

<li>

#### Windows
</li>
</ul>


### Delivery
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Configuration               |Options and location for client-side Delivery configuration                             |
| --     |Not Started    |Local Storage               |Client-side storage for software installation information                               |

<ul>
<li>

#### Linux
</li>

<li>

#### macOS
</li>

<li>

#### Windows
</li>
</ul>


### Discovery
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Configuration               |Options and location for client-side Discovery configuration                            |
| --     |Not Started    |Local Storage               |Client-side storage for scan discovery information                                      |
| --     |Not Started    |Scan Messaging              |Message format for scan discovery information                                           |

<ul>
<li>

#### Linux
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |nmap integration            |Integration with nmap on Linux                                                          |
</li>

<li>

#### macOS
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |nmap integration            |Integration with nmap on macOS                                                          |
</li>

<li>

#### Windows
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |nmap integration            |Integration with nmap on Windows                                                        |
</li>
</ul>


### Efficiency
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Configuration               |Options and location for client-side Efficiency configuration                           |
| --     |Not Started    |Local Storage               |Client-side storage for endpoint performance information                                |

<ul>
<li>

#### Linux
</li>

<li>

#### macOS
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |System Profiler Integration |Parsing and storing information from system_profiler                                    |
</li>

<li>

#### Windows
</li>
</ul>


### Integrity

|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#9654; |*In Progress*  |Local Storage               |Client-side storage for filesystem information                                          |
|&#9654; |*In Progress*  |Alert Messaging             |Message format for filesystem modification alerts                                       |
| --     |Not Started    |Bulk Alert Transmission     |Message format for sending stored/queued alerts                                         |

<ul>
<li>

#### Linux
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#9654; |*In Progress*  |Real Time Monitor           |OS/Kernel hooks to monitor filesystem changes in real time                              |
| --     |Not Started    |Checksum Scanning           |Periodically performs checksum calculations of monitored files                          |
</li>

<li>

#### macOS
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#9654; |*In Progress*  |Real Time Monitor           |OS/Kernel hooks to monitor filesystem changes in real time                              |
| --     |Not Started    |Checksum Scanning           |Periodically performs checksum calculations of monitored files                          |
</li>

<li>

#### Windows
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
|&#9654; |*In Progress*  |Real Time Monitor           |OS/Kernel hooks to monitor filesystem changes in real time                              |
| --     |Not Started    |Checksum Scanning           |Periodically performs checksum calculations of monitored files                          |
</li>
</ul>


### Inventory
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Configuration               |Options and location for client-side Inventory configuration                            |
<ul>
<li>

#### Linux
</li>

<li>

#### macOS
</li>

<li>

#### Windows
</li>
</ul>


### Policy

|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Configuration               |Options and location for client-side Policy configuration                               |
| --     |Not Started    |YARA Parser                 |Parser for reading and applying YARA-based rulesets                                     |
| --     |Not Started    |Network Inspection Engine   |Engine for inspecting and actioning network traffic                                     |
| --     |Not Started    |File Inspection Engine      |Engine for inspecting and actioning files and contents                                  |
<ul>
<li>
  
#### Linux
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Network Hooking             |OS/Kernel interface for network monitoring/management                                   |
| --     |Not Started    |IDS/IPS Integration         |Create or integrate intrusion detection/prevention systems                              |
| --     |Not Started    |Firewall Management         |Modify on-device firewall rules according to stored configuration                       |
</li>

<li>

#### macOS
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Network Hooking             |OS/Kernel interface for network monitoring/management                                   |
| --     |Not Started    |IDS/IPS Integration         |Create or integrate intrusion detection/prevention systems                              |
| --     |Not Started    |Firewall Management         |Modify on-device firewall rules according to stored configuration                       |
</li>

<li>

#### Windows
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Network Hooking             |OS/Kernel interface for network monitoring/management                                   |
| --     |Not Started    |IDS/IPS Integration         |Create or integrate intrusion detection/prevention systems                              |
| --     |Not Started    |Firewall Management         |Modify on-device firewall rules according to stored configuration                       |
</li>
</ul>


### Notify

<ul>
<li>

#### Linux
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Notification Utility        |Client-side utility to display custom notifications to users                            |
</li>

<li>

#### macOS
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Notification Utility        |Client-side utility to display custom notifications to users                            |
</li>

<li>

#### Windows
|        |Status         |Task                        |Description                                                                             |
|--------|---------------|----------------------------|----------------------------------------------------------------------------------------|
| --     |Not Started    |Notification Utility        |Client-side utility to display custom notifications to users                            |
</li>
</ul>

<br>
<br>

## Core Content

### Sensors

<ul>

<li>

#### Computer Name

|        |Status         |OS |
|--------|---------------|---|
|&#10003;|**Completed**  |LIN|
|&#10003;|**Completed**  |MAC|
|&#10003;|**Completed**  |WIN|
</li>

<li>

#### Operating System

|        |Status         |OS |
|--------|---------------|---|
|&#10003;|**Completed**  |LIN|
|&#10003;|**Completed**  |MAC|
|&#10003;|**Completed**  |WIN|
</li>

<li>

#### Manufacturer

|        |Status         |OS |
|--------|---------------|---|
|&#10003;|**Completed**  |LIN|
|&#10003;|**Completed**  |MAC|
|&#10003;|**Completed**  |WIN|
</li>

<li>

#### BIOS Information

|        |Status         |OS |
|--------|---------------|---|
|&#10003;|**Completed**  |LIN|
|&#10003;|**Completed**  |WIN|
</li>

<li>

#### CPU Information

|        |Status         |OS |
|--------|---------------|---|
| --     |Not Started    |LIN|
| --     |Not Started    |MAC|
| --     |Not Started    |WIN|
</li>

<li>

#### CPU Architecture

|        |Status         |OS |
|--------|---------------|---|
|&#10003;|**Completed**  |LIN|
|&#10003;|**Completed**  |MAC|
|&#10003;|**Completed**  |WIN|
</li>

<li>

#### Disk Information

|        |Status         |OS |
|--------|---------------|---|
| --     |Not Started    |LIN|
| --     |Not Started    |MAC|
| --     |Not Started    |WIN|
</li>

<li>

#### Memory Information

|        |Status         |OS |
|--------|---------------|---|
| --     |Not Started    |LIN|
| --     |Not Started    |MAC|
| --     |Not Started    |WIN|
</li>

<li>

#### Uptime

|        |Status         |OS |
|--------|---------------|---|
|&#10003;|**Completed**  |LIN|
|&#10003;|**Completed**  |MAC|
|&#10003;|**Completed**  |WIN|
</li>

<li>

#### IP Address

|        |Status         |OS |
|--------|---------------|---|
|&#10003;|**Completed**  |LIN|
|&#10003;|**Completed**  |MAC|
|&#10003;|**Completed**  |WIN|
</li>

<li>

#### In Subnet

|        |Status         |OS |
|--------|---------------|---|
|&#10003;|**Completed**  |LIN|
|&#10003;|**Completed**  |MAC|
|&#10003;|**Completed**  |WIN|
</li>

<li>

#### File Exists

|        |Status         |OS |
|--------|---------------|---|
|&#10003;|**Completed**  |LIN|
|&#10003;|**Completed**  |MAC|
|&#10003;|**Completed**  |WIN|
</li>

<li>

#### Directory Exists

|        |Status         |OS |
|--------|---------------|---|
|&#10003;|**Completed**  |LIN|
|&#10003;|**Completed**  |MAC|
|&#10003;|**Completed**  |WIN|
</li>

<li>

#### Installed Applications

|        |Status         |OS |
|--------|---------------|---|
|&#10003;|**Completed**  |LIN|
|&#10003;|**Completed**  |MAC|
|&#10003;|**Completed**  |WIN|
</li>

<li>

#### Installed Packages

|        |Status         |OS |
|--------|---------------|---|
|&#10003;|**Completed**  |LIN|
|&#10003;|**Completed**  |MAC|
</li>

<li>

#### Is Virtual

|        |Status         |OS |
|--------|---------------|---|
|&#10003;|**Completed**  |LIN|
|&#10003;|**Completed**  |MAC|
|&#10003;|**Completed**  |WIN|
</li>

<li>

#### Kernel Information

|        |Status         |OS |
|--------|---------------|---|
| --     |Not Started    |LIN|
| --     |Not Started    |MAC|
| --     |Not Started    |WIN|
</li>

<li>

#### Last Logged-In User

|        |Status         |OS |
|--------|---------------|---|
|&#10003;|**Completed**  |LIN|
|&#10003;|**Completed**  |MAC|
|&#10003;|**Completed**  |WIN|
</li>

<li>

#### System Services Information

|        |Status         |OS |
|--------|---------------|---|
| --     |Not Started    |LIN|
| --     |Not Started    |MAC|
| --     |Not Started    |WIN|
</li>

<li>

#### Running Processes

|        |Status         |OS |
|--------|---------------|---|
| --     |Not Started    |LIN|
| --     |Not Started    |MAC|
| --     |Not Started    |WIN|
</li>

</ul>

### Packages

<br>
<br>

