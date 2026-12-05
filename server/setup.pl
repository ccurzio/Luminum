#!/usr/bin/perl -w
#
# Luminum Server Setup Wizard
# by Christopher R. Curzio (ccurzio@luminum.net)
#
# Drives the Luminum::Setup installer backend. Three interfaces:
#   - curses (default, requires Curses::UI)
#   - text   (--textonly, or automatic when Curses::UI is unavailable)
#   - non-interactive (--noninteractive plus parameter flags, for
#     unattended installs and testing)
#
# Must be run as root (the installer writes system-wide state).
#
# Non-interactive example:
#   perl setup.pl --noninteractive --yes \
#       --shost luminum.example.com --laddr 192.0.2.10 --lport 10465 \
#       --install-root /opt/Luminum/LuminumServer

use strict;
use POSIX ();
use Socket qw(inet_aton AF_INET);
use Term::ANSIColor;
use Text::Wrap;
use FindBin qw($Bin);
use Cwd qw(getcwd);
use lib "$Bin/lib";
use Luminum::Setup;

# Term::ReadKey is only needed for no-echo password entry in text mode.
eval { require Term::ReadKey; Term::ReadKey->import(); };
my $have_readkey = !$@;

my $text = 0;
my $lang;
my $win;
my $label;
my $wizard;
my $wizlabel;
my $wizbuttons;
my $wizaction;
my $path = "/opt/Luminum/LuminumServer";

my $mainlabel;
my $breaklabel;
my $introlabel;
my $abortlabel;
my $existlabel;
my $rconflabel;
my $badoplabel;
my $nextbutton;
my $backbutton;
my $exitbutton;
my $nextbsc;
my $backbsc;
my $exitbsc;
my $reconfsc;
my $newconfsc;
my $reconfbutton;
my $newconfbutton;
my $nocurseslabel;
my $changed = 0;
my $cancelwarnlabel;
my $yesbutton;
my $nobutton;
my $yesbsc;
my $nobsc;
my $okbutton;
my $emailreqlabel;
my $emailinvlabel;
my $genpasslabel;
my $certtitle;
my $certgen;
my $certgenkey;
my $certimport;
my $certuseexisting;
my $certnewcawarn;
my $certfilel;
my $keyfilel;
my $keypassl;
my $certerr;
my $certerrkey;
my $certnonsel;
my $certkeyprompt;
my $certpassprompt;
my $certcertprompt;
my $startlabel;
my $steptrans;

if ($ENV{LANG} =~ /en_/ || $ENV{LANG} eq "") {
	$lang = "EN";
	$mainlabel = "Luminum Server Setup\n";
	$mainlabel .= "-" x length($mainlabel);
	chop($mainlabel);
	$nextbutton = " Next > ";
	$backbutton = " < Back ";
	$exitbutton = " Cancel ";
	$nextbsc = "N";
	$backbsc = "B";
	$exitbsc = "C";
	$breaklabel = "NOTE: Use CTRL+C to cancel setup at any time. Unsaved changes will be lost.";
	$introlabel = "Welcome to the Luminum Server setup wizard. This tool will guide you through the steps to install Luminum Server on this system.";
	$existlabel = "An existing Luminum Server configuration was found:";
	$rconflabel = "Do you want to [r]econfigure the system, or [c]reate a new configuration?";
	$reconfsc = "R";
	$newconfsc = "C";
	$badoplabel = "Invalid option";
	$reconfbutton = " Reconfigure ";
	$newconfbutton = " New Config ";
	$nocurseslabel = "Curses::UI is not available. Run setup with --textonly for a text-based interface.";
	$cancelwarnlabel = "Unsaved changes will be lost. Are you sure you want to cancel?";
	$yesbutton = " Yes ";
	$nobutton = " No ";
	$yesbsc = "Y";
	$nobsc = "N";
	$okbutton = " OK ";
	$emailreqlabel = "The admin email field must be populated before continuing.";
	$emailinvlabel = "The admin email address is not in a valid format. Please enter a valid email address before continuing.";
	$genpasslabel = "If an admin password is not provided one will be generated automatically. Do you want to continue?";
	$certtitle = "Certificate Configuration";
	$certgen = "Generate a new certificate (new private key)";
	$certgenkey = "Generate a new certificate (existing private key)";
	$certimport = "Import an existing certificate and private key";
	$certuseexisting = "Use the existing certificate";
	$certnewcawarn = "NOTE: a new certificate creates a new CA; existing clients will no longer verify the server and must be re-provisioned.";
	$certfilel = "Certificate File";
	$keyfilel = "Private Key File";
	$keypassl = "Key Passphrase";
	$certerr = "Certificate and private key paths are required for import.";
	$certerrkey = "Private key path is required.";
	$certnonsel = "Please select a certificate option.";
	$certkeyprompt = "Path to existing private key";
	$certpassprompt = "Key passphrase (blank if none)";
	$certcertprompt = "Path to certificate";
	$startlabel = "Starting...";
	$steptrans = {};
	}
elsif ($ENV{LANG} =~ /de_/) {
	$lang = "DE";
	$mainlabel = "Luminum Server Aufstellen";
	$mainlabel .= "-" x length($mainlabel);
	chop($mainlabel);
	$nextbutton = " Nächste > ";
	$backbutton = "< Zurück ";
	$exitbutton = " Stornieren ";
	$nextbsc = "N";
	$backbsc = "Z";
	$exitbsc = "S";
	$breaklabel = "HINWEIS: Mit STRG+C können Sie das Setup jederzeit abbrechen. Nicht gespeicherte Änderungen gehen verloren.";
	$introlabel = "Willkommen beim Luminum Server-Setup-Assistenten. Dieses Tool führt Sie durch die einzelnen Schritte zur Installation von Luminum Server auf diesem System.";
	$existlabel = "Es wurde eine vorhandene Luminum-Serverkonfiguration gefunden:";
	$rconflabel = "Möchten Sie das System neu [k]onfigurieren oder eine [n]eue Konfiguration erstellen?";
	$reconfsc = "K";
	$newconfsc = "N";
	$badoplabel = "Ungültige option";
	$reconfbutton = " Neukonfigurieren ";
	$newconfbutton = " Neue Konfig. ";
	$nocurseslabel = "Curses::UI ist nicht verfügbar. Führen Sie das Setup mit --textonly für eine textbasierte Oberfläche aus.";
	$cancelwarnlabel = "Nicht gespeicherte Änderungen gehen verloren. Möchten Sie den Vorgang wirklich abbrechen?";
	$yesbutton = " Ja ";
	$nobutton = " Nein ";
	$yesbsc = "J";
	$nobsc = "N";
	$okbutton = " OK ";
	$emailreqlabel = "Das Feld für die Administrator-E-Mail-Adresse muss ausgefüllt werden, um fortzufahren.";
	$emailinvlabel = "Die Administrator-E-Mail-Adresse hat kein gültiges Format. Bitte geben Sie eine gültige E-Mail-Adresse ein, um fortzufahren.";
	$genpasslabel = "Wenn kein Administrator-Kennwort angegeben wird, wird automatisch eines generiert. Möchten Sie fortfahren?";
	$certtitle = "Zertifikatskonfiguration";
	$certgen = "Neues Zertifikat erstellen (neuer privater Schlüssel)";
	$certgenkey = "Neues Zertifikat erstellen (vorhandener privater Schlüssel)";
	$certimport = "Vorhandenes Zertifikat und privaten Schlüssel importieren";
	$certuseexisting = "Vorhandenes Zertifikat verwenden";
	$certnewcawarn = "HINWEIS: Ein neues Zertifikat erzeugt eine neue CA; bestehende Endpunkte müssen neu provisioniert werden.";
	$certfilel = "Zertifikatsdatei";
	$keyfilel = "Private Schlüsseldatei";
	$keypassl = "Schlüsselkennwort";
	$certerr = "Für den Import sind Zertifikats- und Schlüsselpfad erforderlich.";
	$certerrkey = "Der Pfad zum privaten Schlüssel ist erforderlich.";
	$certnonsel = "Bitte wählen Sie eine Zertifikatsoption.";
	$certkeyprompt = "Pfad zum vorhandenen privaten Schlüssel";
	$certpassprompt = "Schlüsselkennwort (leer, wenn keines)";
	$certcertprompt = "Pfad zum Zertifikat";
	$startlabel = "Starte...";
	$steptrans = {
		"Checking dependencies..." => "Prüfe Abhängigkeiten...",
		"Synchronizing server files..." => "Synchronisiere Serverdateien...",
		"Setting up database..." => "Richte Datenbank ein...",
		"Generating server certificate..." => "Erstelle Serverzertifikat...",
		"Generating server certificate from existing key..." => "Erstelle Serverzertifikat aus vorhandenem Schlüssel...",
		"Importing server certificate..." => "Importiere Serverzertifikat...",
		"Provisioning MQTT broker..." => "Richte MQTT-Broker ein...",
		"Generating server identity..." => "Erzeuge Serveridentität...",
		"Writing configuration files..." => "Schreibe Konfigurationsdateien...",
		"Seeding database configuration..." => "Lege Datenbankkonfiguration an...",
		"Writing web console configuration..." => "Schreibe Web-Konsolenkonfiguration...",
		"Installing service management..." => "Installiere Diensteverwaltung...",
		"Starting and verifying services..." => "Starte und überprüfe Dienste...",
		};
	}
elsif ($ENV{LANG} =~ /it_/) {
	$lang = "IT";
	$mainlabel = "Luminum Server Impostare";
	$mainlabel .= "-" x length($mainlabel);
	chop($mainlabel);
	$nextbutton = " Prossimo > ";
	$backbutton = "< Precedente ";
	$exitbutton = " Cancellare ";
	$nextbsc = "P";
	$backbsc = "r";
	$exitbsc = "C";
	$breaklabel = "NOTA: Utilizzare CTRL+C per annullare la configurazione in qualsiasi momento. Le modifiche non salvate andranno perse.";
	$introlabel = "Benvenuti alla procedura guidata di installazione di Luminum Server. Questo strumento vi guiderà attraverso i passaggi necessari per installare Luminum Server su questo sistema.";
	$existlabel = "È stata trovata una configurazione esistente del server Luminum:";
	$rconflabel = "Vuoi [r]iconfigurare il sistema o [c]reare una nuova configurazione?";
	$reconfsc = "R";
	$newconfsc = "C";
	$badoplabel = "Opzione non valida";
	$reconfbutton = " Riconfigurà ";
	$newconfbutton = " Nuova Conf. ";
	$nocurseslabel = "Curses::UI non è disponibile. Eseguire il setup con --textonly per un'interfaccia testuale.";
	$cancelwarnlabel = "Le modifiche non salvate andranno perse. Sei sicuro di voler annullare?";
	$yesbutton = " Sì ";
	$nobutton = " No ";
	$yesbsc = "S";
	$nobsc = "N";
	$okbutton = " OK ";
	$emailreqlabel = "Il campo e-mail dell'amministratore deve essere compilato per continuare.";
	$emailinvlabel = "L'indirizzo e-mail dell'amministratore non è in un formato valido. Inserire un indirizzo e-mail valido per continuare.";
	$genpasslabel = "Se non viene fornita una password amministratore, ne verrà generata una automaticamente. Vuoi continuare?";
	$certtitle = "Configurazione Certificato";
	$certgen = "Genera un nuovo certificato (nuova chiave privata)";
	$certgenkey = "Genera un nuovo certificato (chiave privata esistente)";
	$certimport = "Importa un certificato e una chiave privata esistenti";
	$certuseexisting = "Usa il certificato esistente";
	$certnewcawarn = "NOTA: un nuovo certificato crea una nuova CA; gli endpoint esistenti dovranno essere riprovisionati.";
	$certfilel = "File Certificato";
	$keyfilel = "File Chiave Privata";
	$keypassl = "Passphrase Chiave";
	$certerr = "Per l'importazione sono richiesti i percorsi di certificato e chiave.";
	$certerrkey = "Il percorso della chiave privata è richiesto.";
	$certnonsel = "Selezionare un'opzione del certificato.";
	$certkeyprompt = "Percorso della chiave privata esistente";
	$certpassprompt = "Passphrase della chiave (vuoto se assente)";
	$certcertprompt = "Percorso del certificato";
	$startlabel = "Avvio...";
	$steptrans = {
		"Checking dependencies..." => "Verifica delle dipendenze...",
		"Synchronizing server files..." => "Sincronizzazione dei file del server...",
		"Setting up database..." => "Configurazione del database...",
		"Generating server certificate..." => "Generazione del certificato del server...",
		"Generating server certificate from existing key..." => "Generazione del certificato del server dalla chiave esistente...",
		"Importing server certificate..." => "Importazione del certificato del server...",
		"Provisioning MQTT broker..." => "Configurazione del broker MQTT...",
		"Generating server identity..." => "Generazione dell'identità del server...",
		"Writing configuration files..." => "Scrittura dei file di configurazione...",
		"Seeding database configuration..." => "Inizializzazione della configurazione del database...",
		"Writing web console configuration..." => "Scrittura della configurazione della console web...",
		"Installing service management..." => "Installazione della gestione dei servizi...",
		"Starting and verifying services..." => "Avvio e verifica dei servizi...",
		};
	}
elsif ($ENV{LANG} =~ /fr_/) {
	$lang = "FR";
	$mainlabel = "Luminum Server Installation";
	$mainlabel .= "-" x length($mainlabel);
	chop($mainlabel);
	$nextbutton = " Suivant > ";
	$backbutton = "< Précédent ";
	$exitbutton = " Annuler ";
	$nextbsc = "S";
	$backbsc = "P";
	$exitbsc = "A";
	$breaklabel = "REMARQUE : Utilisez Ctrl+C pour annuler l'installation à tout moment. Les modifications non enregistrées seront perdues.";
	$introlabel = "Bienvenue dans l'assistant d'installation de Luminum Server. Cet outil vous guidera pas à pas pour installer Luminum Server sur votre système.";
	$existlabel = "Une configuration de serveur Luminum existante a été trouvée :";
	$rconflabel = "Voulez-vous [r]econfigurer le système ou [c]réer une nouvelle configuration ?";
	$reconfsc = "R";
	$newconfsc = "C";
	$badoplabel = "Option invalide";
	$reconfbutton = " Reconfigurer ";
	$newconfbutton = " Nouvelle Conf. ";
	$nocurseslabel = "Curses::UI n'est pas disponible. Lancez l'installation avec --textonly pour une interface en mode texte.";
	$cancelwarnlabel = "Les modifications non enregistrées seront perdues. Voulez-vous vraiment annuler ?";
	$yesbutton = " Oui ";
	$nobutton = " Non ";
	$yesbsc = "O";
	$nobsc = "N";
	$okbutton = " OK ";
	$emailreqlabel = "Le champ e-mail de l'administrateur doit être rempli pour continuer.";
	$emailinvlabel = "L'adresse e-mail de l'administrateur n'est pas dans un format valide. Veuillez saisir une adresse e-mail valide pour continuer.";
	$genpasslabel = "Si aucun mot de passe d'administrateur n'est fourni, un mot de passe sera généré automatiquement. Voulez-vous continuer ?";
	$certtitle = "Configuration du Certificat";
	$certgen = "Générer un nouveau certificat (nouvelle clé privée)";
	$certgenkey = "Générer un nouveau certificat (clé privée existante)";
	$certimport = "Importer un certificat et une clé privée existants";
	$certuseexisting = "Utiliser le certificat existant";
	$certnewcawarn = "REMARQUE : un nouveau certificat crée une nouvelle CA ; les points de terminaison existants devront être reprovisionnés.";
	$certfilel = "Fichier Certificat";
	$keyfilel = "Fichier Clé Privée";
	$keypassl = "Passphrase de Clé";
	$certerr = "Les chemins du certificat et de la clé sont requis pour l'importation.";
	$certerrkey = "Le chemin de la clé privée est requis.";
	$certnonsel = "Veuillez sélectionner une option de certificat.";
	$certkeyprompt = "Chemin de la clé privée existante";
	$certpassprompt = "Passphrase de la clé (vide si aucune)";
	$certcertprompt = "Chemin du certificat";
	$startlabel = "Démarrage...";
	$steptrans = {
		"Checking dependencies..." => "Vérification des dépendances...",
		"Synchronizing server files..." => "Synchronisation des fichiers du serveur...",
		"Setting up database..." => "Configuration de la base de données...",
		"Generating server certificate..." => "Génération du certificat du serveur...",
		"Generating server certificate from existing key..." => "Génération du certificat du serveur à partir de la clé existante...",
		"Importing server certificate..." => "Importation du certificat du serveur...",
		"Provisioning MQTT broker..." => "Configuration du broker MQTT...",
		"Generating server identity..." => "Génération de l'identité du serveur...",
		"Writing configuration files..." => "Écriture des fichiers de configuration...",
		"Seeding database configuration..." => "Initialisation de la configuration de la base de données...",
		"Writing web console configuration..." => "Écriture de la configuration de la console web...",
		"Installing service management..." => "Installation de la gestion des services...",
		"Starting and verifying services..." => "Démarrage et vérification des services...",
		};
	}
elsif ($ENV{LANG} =~ /es_/) {
	$lang = "ES";
	$mainlabel = "Luminum Server Configuración";
	$mainlabel .= "-" x length($mainlabel);
	chop($mainlabel);
	$nextbutton = " Próximo >";
	$backbutton = "< Previo ";
	$exitbutton = " Cancelar ";
	$nextbsc = "P";
	$backbsc = "v";
	$exitbsc = "C";
	$breaklabel = "NOTA: Use CTRL+C para cancelar la configuración en cualquier momento. Los cambios no guardados se perderán.";
	$introlabel = "Bienvenido al asistente de configuración de Luminum Server. Esta herramienta le guiará por los pasos para instalar Luminum Server en este sistema.";
	$existlabel = "Se encontró una configuración de servidor Luminum existente:";
	$rconflabel = "¿Desea [r]econfigurar el sistema o [c]rear una nueva configuración?";
	$reconfsc = "R";
	$newconfsc = "C";
	$badoplabel = "Opción no válida";
	$reconfbutton = " Reconfigurar ";
	$newconfbutton = " Nueva Conf. ";
	$nocurseslabel = "Curses::UI no está disponible. Ejecute la configuración con --textonly para una interfaz de texto.";
	$cancelwarnlabel = "Los cambios no guardados se perderán. ¿Está seguro de que desea cancelar?";
	$yesbutton = " Sí ";
	$nobutton = " No ";
	$yesbsc = "S";
	$nobsc = "N";
	$okbutton = " OK ";
	$emailreqlabel = "El campo de correo electrónico del administrador debe estar rellenado para continuar.";
	$emailinvlabel = "La dirección de correo electrónico del administrador no tiene un formato válido. Introduzca una dirección de correo electrónico válida para continuar.";
	$genpasslabel = "Si no se proporciona una contraseña de administrador, se generará una automáticamente. ¿Desea continuar?";
	$certtitle = "Configuración del Certificado";
	$certgen = "Generar un nuevo certificado (nueva clave privada)";
	$certgenkey = "Generar un nuevo certificado (clave privada existente)";
	$certimport = "Importar un certificado y una clave privada existentes";
	$certuseexisting = "Usar el certificado existente";
	$certnewcawarn = "NOTA: un nuevo certificado crea una nueva CA; los puntos de terminación existentes deberán reprovisionarse.";
	$certfilel = "Archivo de Certificado";
	$keyfilel = "Archivo de Clave Privada";
	$keypassl = "Passphrase de Clave";
	$certerr = "Los caminos del certificado y de la clave son necesarios para importar.";
	$certerrkey = "El camino de la clave privada es necesario.";
	$certnonsel = "Seleccione una opción de certificado.";
	$certkeyprompt = "Camino a la clave privada existente";
	$certpassprompt = "Passphrase de la clave (vacío si no tiene)";
	$certcertprompt = "Camino al certificado";
	$startlabel = "Inicio...";
	$steptrans = {
		"Checking dependencies..." => "Comprobando dependencias...",
		"Synchronizing server files..." => "Sincronizando archivos del servidor...",
		"Setting up database..." => "Configurando la base de datos...",
		"Generating server certificate..." => "Generando certificado del servidor...",
		"Generating server certificate from existing key..." => "Generando certificado del servidor desde la clave existente...",
		"Importing server certificate..." => "Importando certificado del servidor...",
		"Provisioning MQTT broker..." => "Configurando el broker MQTT...",
		"Generating server identity..." => "Generando la identidad del servidor...",
		"Writing configuration files..." => "Escribiendo archivos de configuración...",
		"Seeding database configuration..." => "Inicializando la configuración de la base de datos...",
		"Writing web console configuration..." => "Escribiendo la configuración de la consola web...",
		"Installing service management..." => "Instalando la gestión de servicios...",
		"Starting and verifying services..." => "Iniciando y verificando los servicios...",
		};
	}
else {
	$lang = "EN";
	$mainlabel = "Luminum Server Setup\n";
	$mainlabel .= "-" x length($mainlabel);
	chop($mainlabel);
	$nextbutton = " Next > ";
	$backbutton = " < Back ";
	$exitbutton = " Cancel ";
	$nextbsc = "N";
	$backbsc = "B";
	$exitbsc = "C";
	$breaklabel = "NOTE: Use CTRL+C to cancel setup at any time. Unsaved changes will be lost.";
	$introlabel = "Welcome to the Luminum Server setup wizard. This tool will guide you through the steps to install Luminum Server on this system.";
	$existlabel = "An existing Luminum Server configuration was found:";
	$rconflabel = "Do you want to [r]econfigure the system, or [c]reate a new configuration?";
	$reconfsc = "R";
	$newconfsc = "C";
	$badoplabel = "Invalid option";
	$reconfbutton = " Reconfigure ";
	$newconfbutton = " New Config ";
	$nocurseslabel = "Curses::UI is not available. Run setup with --textonly for a text-based interface.";
	$cancelwarnlabel = "Unsaved changes will be lost. Are you sure you want to cancel?";
	$yesbutton = " Yes ";
	$nobutton = " No ";
	$yesbsc = "Y";
	$nobsc = "N";
	$okbutton = " OK ";
	$emailreqlabel = "The admin email field must be populated before continuing.";
	$emailinvlabel = "The admin email address is not in a valid format. Please enter a valid email address before continuing.";
	$genpasslabel = "If an admin password is not provided one will be generated automatically. Do you want to continue?";
	$certtitle = "Certificate Configuration";
	$certgen = "Generate a new certificate (new private key)";
	$certgenkey = "Generate a new certificate (existing private key)";
	$certimport = "Import an existing certificate and private key";
	$certuseexisting = "Use the existing certificate";
	$certnewcawarn = "NOTE: a new certificate creates a new CA; existing clients will no longer verify the server and must be re-provisioned.";
	$certfilel = "Certificate File";
	$keyfilel = "Private Key File";
	$keypassl = "Key Passphrase";
	$certerr = "Certificate and private key paths are required for import.";
	$certerrkey = "Private key path is required.";
	$certnonsel = "Please select a certificate option.";
	$certkeyprompt = "Path to existing private key";
	$certpassprompt = "Key passphrase (blank if none)";
	$certcertprompt = "Path to certificate";
	$startlabel = "Starting...";
	$steptrans = {};
	}

# ---------------------------------------------------------------------------
# Command-line options
# ---------------------------------------------------------------------------

my %opt = (
	textonly         => 0,
	noninteractive   => 0,
	yes              => 0,
	start            => 1,
	preserve_signing => 0,
	install_root     => $path,
	);
my @valueopts = qw(shost laddr lport dcport waddr wport dbpass dbsocket dbhost dbuser dbadmin dbadminpass adminuser adminpass adminemail perl5lib srcdir certmode keymode cert key keypass);

my $root_given = 0;
my $i = 0;
while ($i < scalar(@ARGV)) {
	my $arg = $ARGV[$i];
	if ($arg eq "--textonly") { $opt{textonly} = 1; }
	elsif ($arg eq "--noninteractive") { $opt{noninteractive} = 1; }
	elsif ($arg eq "--yes") { $opt{yes} = 1; }
	elsif ($arg eq "--no-start") { $opt{start} = 0; }
	elsif ($arg eq "--preserve-signing") { $opt{preserve_signing} = 1; }
	elsif ($arg eq "--help" || $arg eq "-h") { usage(); exit 0; }
	elsif ($arg =~ /^--([a-z0-9-]+)$/) {
		my $name = $1;
		if (grep(/^$name$/, @valueopts) || $name eq "install-root") {
			$i++;
			unless ($i < scalar(@ARGV)) { die "Missing value for --$name\n"; }
			$name = "install_root" if $name eq "install-root";
			$root_given = 1 if $name eq "install_root";
			$opt{$name} = $ARGV[$i];
			}
		else { die "Unknown option: --$name (see --help)\n"; }
		}
	elsif ($arg =~ /^--([a-z0-9-]+)=(.*)$/) {
		my ($name, $val) = ($1, $2);
		$name = "install_root" if $name eq "install-root";
		if (grep(/^$name$/, @valueopts) || $name eq "install_root") {
			$root_given = 1 if $name eq "install_root";
			$opt{$name} = $val;
			}
		else { die "Unknown option: --$name (see --help)\n"; }
		}
	else { die "Unknown argument: $arg (see --help)\n"; }
	$i++;
	}

# A previous install records itself in <etc>/luminum.conf (a symlink into
# the install tree's luminum.conf record). When --install-root was not
# given, default to the recorded install path so the existing-configuration
# check and the parameter dialog find the install wherever it lives on the
# server. LUMINUM_ETC redirects the record location (tests).
my $etcdir = $ENV{LUMINUM_ETC} || "/etc";
unless ($root_given) {
	my $etcrec = "$etcdir/luminum.conf";
	if (-f $etcrec && open(my $rh, "<", $etcrec)) {
		while (<$rh>) {
			if (/^INSTALLPATH = (.+?)\s*$/) {
				my $p = $1;
				$opt{install_root} = $p if -d $p;
				last;
				}
			}
		close($rh);
		}
	}

# The installer writes system-wide state (the install tree, nginx and
# php-fpm configs, systemd units) and restarts services, so it must run
# as root. Tests that drive setup.pl against a scratch database as an
# unprivileged user set LUMINUM_SETUP_ALLOW_NONROOT=1 to bypass the
# check.
unless ($> == 0 || $ENV{LUMINUM_SETUP_ALLOW_NONROOT}) {
	die "Luminum Server setup must be run as root.\n";
	}

sub usage {
	print <<EOF;
Luminum Server Setup

Options:
  --noninteractive   run without prompts (requires --shost and --laddr)
  --yes              do not ask for final confirmation
  --no-start         install without starting services
  --textonly         use the text interface instead of curses
  --install-root P   installation directory (default /opt/Luminum/LuminumServer,
                     or the path recorded by a previous install in /etc/luminum.conf)
  --shost NAME       server hostname (certificate name; required)
  --laddr ADDR       broker listener address (required)
  --lport N          broker listener port (default 10465)
  --dcport N         client Direct Connect port (default 10550)
  --waddr ADDR       web console address (default 0.0.0.0)
  --wport N          web console port (default 443)
  --dbuser NAME      database user (default luminum)
  --dbpass PASS      database password (default: generated)
  --dbhost HOST      database host (default: local socket)
  --dbsocket PATH    database socket (default /var/run/mysqld/mysqld.sock)
  --dbadmin NAME     database admin user for schema setup (default root)
  --dbadminpass PASS database admin password (default: none)
  --adminuser NAME   console admin username (default lumadmin)
  --adminpass PASS   console admin password (default: generated)
  --adminemail ADDR  email for the admin account (set at creation)
  --perl5lib PATH    PERL5LIB for the broker start script
  --srcdir PATH      source tree to install from (default: this directory)
  --certmode M       certificate mode: generate (default) or import
  --keymode M        key mode for generate: new (default) or existing
  --cert PATH        existing certificate to import
  --key PATH         existing private key (import, or keymode existing)
  --keypass PASS     passphrase for an encrypted private key
  --preserve-signing reuse the installed Ed25519 signing keypair on
                     reconfigure, so existing clients keep verifying
                     the server's signatures
EOF
	}

# ---------------------------------------------------------------------------
# Run the installer with a parameter set
# ---------------------------------------------------------------------------

sub runinstaller {
	my (%p) = @_;
	if ($text == 1) {
		# Offer to install missing dependencies before the installer
		# fails (Setup.pm detects them before any file is written).
		$p{deps_offer} = sub {
			my ($missing) = @_;
			print "\nThe following dependencies are missing:\n";
			print "  $_\n" for @$missing;
			print "\nInstall them now with the system package manager? [y/N] ";
			my $ans = <STDIN>;
			chomp($ans) if defined $ans;
			return (defined $ans && $ans =~ /^[yY]/) ? 1 : 0;
			};
		# The database admin account may have no stored password (e.g.
		# MariaDB's unix_socket root); offer to set it to the supplied
		# DB Admin Password.
		$p{adminpw_offer} = sub {
			my ($dbadmin) = @_;
			print "\nThe database $dbadmin account has no password set.\n";
			print "Set the $dbadmin password to the Database Admin Password you provided? [y/N] ";
			my $ans = <STDIN>;
			chomp($ans) if defined $ans;
			return (defined $ans && $ans =~ /^[yY]/) ? 1 : 0;
			};
		}
	my $rc = Luminum::Setup::run(%p);
	if ($text == 1 || $opt{noninteractive}) {
		exit($rc ? 1 : 0);
		}
	return $rc;
	}

# Locate the @INC directories that provide the broker's non-core modules
# (DBI, IO::Socket::SSL, Crypt::Perl) and return them as a colon-joined
# PERL5LIB value. Empty string if none are found (the broker will then
# rely on the default @INC alone).
#
sub detect_perl5lib {
	my @mods = (
		"DBI.pm",
		"IO/Socket/SSL.pm",
		"Crypt/Perl/Ed25519/PrivateKey.pm",
		);
	my %modname = (
		"DBI.pm" => "DBI",
		"IO/Socket/SSL.pm" => "IO::Socket::SSL",
		"Crypt/Perl/Ed25519/PrivateKey.pm" => "Crypt::Perl::Ed25519",
		);
	my %dirs;
	my @missing;
	for my $mod (@mods) {
		my $found = 0;
		for my $dir (@INC) {
			next unless defined $dir && length $dir;
			if (-f "$dir/$mod") {
				$dirs{$dir} = 1;
				$found = 1;
				last;
				}
		}
		push @missing, $modname{$mod} unless $found;
	}
	# Warn early in the text / non-interactive interfaces. In the curses UI
	# this would corrupt the screen; the broker compile check in
	# Luminum::Setup::install_service still catches a missing module there
	# and reports it in the failure dialog.
	if (@missing && ($text == 1 || $opt{noninteractive})) {
		warn "[setup] warning: could not find " . join(", ", @missing)
			. " in \@INC (PERL5LIB=" . ($ENV{PERL5LIB} || "(unset)") . ").\n";
		warn "[setup]           The generated broker start script may lack module paths and the broker may fail to start. Set PERL5LIB to include their directories before running setup.\n";
	}
	return join(":", sort keys %dirs);
	}

# Short human-readable description of a certificate spec (review/summary).
#
sub certdescription {
	my ($c) = @_;
	return "import existing" if $c->{mode} eq "import";
	return "generate (existing key)" if $c->{keymode} eq "existing";
	return "generate new";
	}

# Build the Setup::run parameter list from collected values.
# Callers pass the certificate spec (or undef) as the LAST argument;
# pop it before the hash assignment, since a hash in a list
# assignment would greedily consume the rest of the argument list.
#
sub buildparams {
	my $cs = pop @_;
	my %v = @_;
	my %p = (
		install_root => $v{install_root} || $opt{install_root},
		shost        => $v{shost},
		# The role gate after the intro only lets a primary server reach
		# the installer (secondary/page terminate the wizard).
		srole        => "PRIMARY",
		laddr        => $v{laddr},
		lport        => $v{lport} || 10465,
		dcport       => $v{dcport} || 10550,
		waddr        => $v{waddr},
		wport        => $v{wport} || 443,
		dbuser       => $v{dbuser},
		dbpass       => $v{dbpass},
		dbhost       => $v{dbhost},
		dbsocket     => $v{dbsocket},
		dbadmin      => $v{dbadmin},
		dbadminpass  => $v{dbadminpass},
		adminuser    => $v{adminuser},
		adminpass    => $v{adminpass},
		adminemail   => $v{adminemail},
		perl5lib     => $v{perl5lib},
		start        => $opt{start},
		);
	$p{srcdir} = $v{srcdir} if $v{srcdir};
	# Drop empty optionals so Setup defaults apply.
	for my $k (qw(waddr dbuser dbpass dbhost dbsocket dbadmin dbadminpass adminuser adminpass adminemail perl5lib)) {
		delete $p{$k} unless defined $p{$k} && $p{$k} ne "";
		}
	# The broker needs non-core modules; if the operator didn't supply a
	# perl5lib, use the directories detected above so the generated start
	# scripts export a working PERL5LIB.
	$p{perl5lib} ||= detect_perl5lib();
	$p{ssl} = $cs if $cs;
	return %p;
	}

# ---------------------------------------------------------------------------
# Non-interactive mode
# ---------------------------------------------------------------------------

if ($opt{noninteractive}) {
	unless (defined $opt{shost} && defined $opt{laddr}) {
		die "Non-interactive setup requires --shost and --laddr (see --help)\n";
		}
	die "Invalid --adminemail (not a valid email address)\n"
		if defined $opt{adminemail} && !valid_email($opt{adminemail});
	my $certmode = $opt{certmode} || "generate";
	my $keymode  = $opt{keymode} || "new";
	die "Invalid --certmode (generate|import)\n" unless $certmode =~ /^(generate|import)$/;
	die "Invalid --keymode (new|existing)\n" unless $keymode =~ /^(new|existing)$/;
	my %ssl = (mode => $certmode, keymode => $keymode);
	$ssl{cert} = $opt{cert} if defined $opt{cert};
	$ssl{key} = $opt{key} if defined $opt{key};
	$ssl{keypass} = $opt{keypass} if defined $opt{keypass};
	$ssl{preserve_signing} = 1 if $opt{preserve_signing};
	if ($certmode eq "import") {
		die "Import mode requires --cert and --key\n" unless $ssl{cert} && $ssl{key};
		}
	if ($keymode eq "existing") {
		die "Existing-key mode requires --key\n" unless $ssl{key};
		}
	# Parenthesize the map: without them its LIST would swallow \%ssl
	# as a final iteration and the cert spec would never be passed.
	my %params = buildparams((map { $_ => $opt{$_} } qw(shost laddr lport dcport waddr wport dbuser dbpass dbhost dbsocket dbadmin dbadminpass adminuser adminpass adminemail perl5lib srcdir)), \%ssl);
	print "Luminum Server non-interactive setup\n";
	my $waddr = $params{waddr} || "0.0.0.0";
	print "  Install root:  $params{install_root}\n";
	print "  Server host:   $params{shost}\n";
	print "  Server role:   Primary\n";
	print "  Broker:        $params{laddr}:$params{lport}\n";
	print "  Direct Connect: port $params{dcport}\n";
	print "  Web console:   $waddr:$params{wport}\n";
	print "  Certificate:   " . certdescription(\%ssl) . "\n";
	print "  Start services:" . ($opt{start} ? " yes\n" : " no\n");
	unless ($opt{yes}) {
		print "Proceed? [y/N]: ";
		my $ans = <STDIN>;
		chomp($ans);
		exit 0 unless lc($ans) eq "y" || lc($ans) eq "yes";
		}
	runinstaller(%params);
	exit 0;
	}

# ---------------------------------------------------------------------------
# Text mode parameter collection
# ---------------------------------------------------------------------------

sub textprompt {
	my ($prompt, $default) = @_;
	print $prompt;
	print " [$default]" if defined $default && $default ne "";
	print ": ";
	my $ans = <STDIN>;
	chomp($ans) if defined $ans;
	return (defined $ans && $ans ne "") ? $ans : $default;
	}

sub textpromptpass {
	my ($prompt, $default, $hint) = @_;
	print $prompt;
	if (defined $default && $default ne "") { print " [$default]"; }
	elsif (defined $hint) { print " [$hint]"; }
	else { print " [blank = keep/generate]"; }
	print ": ";
	my $ans;
	if ($have_readkey) {
		ReadMode("noecho");
		$ans = <STDIN>;
		ReadMode("normal");
		print "\n";
		}
	else { $ans = <STDIN>; }
	chomp($ans) if defined $ans;
	return (defined $ans && $ans ne "") ? $ans : $default;
	}

# Pragmatic email format check (local@domain.tld) for the admin email
# prompts - not a full RFC 5322 validation, just catches typos.
#
sub valid_email {
	my ($addr) = @_;
	return defined $addr
		&& $addr =~ /^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$/;
	}

sub collect_params_text {
	print "\nInstallation Parameters\n\n";
	my %v;
	$v{install_root} = textprompt("Installation root", $opt{install_root});
	$v{shost}        = textprompt("Server hostname (certificate name)", $opt{shost});
	$v{laddr}        = textprompt("Broker listener address", $opt{laddr});
	$v{lport}        = textprompt("Broker listener port", $opt{lport} || "10465");
	$v{dcport}       = textprompt("Direct Connect port", $opt{dcport} || "10550");
	$v{wport}        = textprompt("Web console port", $opt{wport} || "443");
	$v{dbsocket}     = textprompt("Database socket", $opt{dbsocket} || "/var/run/mysqld/mysqld.sock");
	# The database admin user is asked (default root); the app DB user and
	# console admin user are fixed (luminum / lumadmin) and not offered.
	$v{dbadmin}      = textprompt("Database admin user", $opt{dbadmin} || "root");
	$v{dbadminpass}  = textpromptpass("Database admin password", $opt{dbadminpass}, "blank = no password");
	$v{dbuser}       = "luminum";
	$v{dbpass}       = textpromptpass("App DB Password", $opt{dbpass});
	$v{adminuser}    = "lumadmin";
	$v{adminpass}    = textpromptpass("Console admin password", $opt{adminpass});
	my $email = textprompt("Admin Email", $opt{adminemail});
	while (!valid_email($email)) {
		print "Invalid email address: $email\n\n" if defined $email && $email ne "";
		# Print the prompt before reading: an eof(STDIN) probe performs a
		# blocking read on a tty with no prompt on screen and eats the
		# user's line. An undef read (EOF) ends the loop.
		print "Admin Email: ";
		my $ans = <STDIN>;
		last unless defined $ans;
		chomp($ans);
		$email = ($ans ne "") ? $ans : $email;
		}
	$v{adminemail} = $email;
	return %v;
	}

# The certificate/key a previous install placed in the install tree's ssl
# directory, when present and not expired: ($cert, $key). Reconfigure offers
# these for reuse instead of the standard certificate options. An expired
# certificate is not offered (the import would fail).
#
sub detect_existing_cert {
	my $ssl = "$opt{install_root}/config/ssl";
	my ($cert, $key) = ("$ssl/server.crt", "$ssl/server.key");
	return () unless -e $cert && -e $key;
	return () unless system("openssl", "x509", "-in", $cert,
		"-noout", "-checkend", "0") == 0;
	return ($cert, $key);
	}

# Text-mode certificate configuration. Returns a spec hash for
# Luminum::Setup (mode/keymode/cert/key/keypass). When ($excert, $exkey)
# are given (a previous install's certificate was detected) the standard
# options are replaced by use-existing / create-new.
#
sub collect_cert_text {
	my ($excert, $exkey) = @_;
	print "\n$certtitle\n\n";
	if (defined $excert) {
		print "[1] $certuseexisting ($excert)\n";
		print "[2] $certgen\n";
		my $sel = "";
		while ($sel ne "1" && $sel ne "2") {
			print "$badoplabel: $sel\n\n" if $sel ne "";
			print "(1|2) [1]: ";
			$sel = <STDIN>;
			$sel = "" unless defined $sel;
			chomp($sel);
			$sel = "1" if $sel eq "";
			}
		if ($sel eq "1") {
			# The installed key is always unencrypted (install_key
			# decrypts on install), so no passphrase prompt is needed.
			# preserve_signing keeps the installed Ed25519 signing
			# keypair, so existing clients keep verifying signatures.
			return (mode => "import", cert => $excert, key => $exkey,
				keypass => "", preserve_signing => 1);
			}
		print "$certnewcawarn\n\n";
		return (mode => "generate", keymode => "new");
		}
	print "[1] $certgen\n";
	print "[2] $certgenkey\n";
	print "[3] $certimport\n";
	my $sel = "";
	while ($sel ne "1" && $sel ne "2" && $sel ne "3") {
		print "$badoplabel: $sel\n\n" if $sel ne "";
		print "(1|2|3) [1]: ";
		$sel = <STDIN>;
		$sel = "" unless defined $sel;
		chomp($sel);
		$sel = "1" if $sel eq "";
		}
	my %s = (mode => "generate", keymode => "new");
	if ($sel eq "2") {
		$s{keymode} = "existing";
		my $k = "";
		while ($k eq "" || !-e $k) {
			$k = textprompt($certkeyprompt) || "";
			print "File not found: $k\n\n" if $k ne "" && !-e $k;
			}
		$s{key} = $k;
		$s{keypass} = textpromptpass($certpassprompt, undef, "blank if none");
		}
	elsif ($sel eq "3") {
		$s{mode} = "import";
		my $c = "";
		while ($c eq "" || !-e $c) {
			$c = textprompt($certcertprompt) || "";
			print "File not found: $c\n\n" if $c ne "" && !-e $c;
			}
		$s{cert} = $c;
		my $k = "";
		while ($k eq "" || !-e $k) {
			$k = textprompt($keyfilel) || "";
			print "File not found: $k\n\n" if $k ne "" && !-e $k;
			}
		$s{key} = $k;
		$s{keypass} = textpromptpass($certpassprompt, undef, "blank if none");
		}
	return %s;
	}

# ---------------------------------------------------------------------------
# Default detection (interactive wizards)
# ---------------------------------------------------------------------------

# First non-loopback IPv4 address of an interface (broker listener default).
# Returns undef when nothing is found.
#
sub detect_laddr {
	my $out = `ip -4 -o addr show 2>/dev/null`;
	for my $line (split /\n/, $out) {
		if ($line =~ /^\d+:\s+(\S+)\s+inet\s+(\d+\.\d+\.\d+\.\d+)/) {
			my ($if, $ip) = ($1, $2);
			next if $if eq "lo" || $ip =~ /^127\./;
			return $ip;
		}
	}
	return undef;
	}

# First existing MariaDB/MySQL socket among the usual locations.
#
sub detect_dbsocket {
	for my $cand ("/var/run/mysqld/mysqld.sock", "/run/mysqld/mysqld.sock",
			"/var/lib/mysql/mysql.sock", "/var/run/mysql/mysql.sock",
			"/tmp/mysqld.sock") {
		return $cand if -S $cand;
	}
	return "/var/run/mysqld/mysqld.sock";   # Debian default
	}

# Server FQDN (certificate name default). Tries the system FQDN first,
# then a reverse DNS lookup of the primary non-loopback address, and
# finally falls back to the short hostname.
#
sub detect_shost {
	my $h = `hostname 2>/dev/null`;
	chomp($h);
	$h = "" unless defined $h;
	my $fq;
	if ($h ne "") {
		my $f = `hostname -f 2>/dev/null`;
		chomp($f);
		$fq = $f if defined $f && $f ne $h && $f =~ /\./
			&& $f =~ /^[A-Za-z0-9_\.\-]+$/;
		}
	if (!defined $fq) {
		my $ip = detect_laddr();
		if (defined $ip) {
			my $packed = inet_aton($ip);
			if (defined $packed) {
				my $name = gethostbyaddr($packed, AF_INET);
				$fq = $name if defined $name && $name ne $h
					&& $name =~ /\./
					&& $name =~ /^[A-Za-z0-9_\.\-]+$/;
				}
			}
		}
	return $fq if defined $fq;
	return ($h =~ /^[A-Za-z0-9_\.\-]+$/) ? $h : undef;
	}

# Populate wizard defaults that can be detected on this system.
#
sub apply_detected_defaults {
	$opt{shost}    ||= detect_shost();
	$opt{laddr}    ||= detect_laddr();
	$opt{dbsocket} ||= detect_dbsocket();
	}

# ---------------------------------------------------------------------------
# Interface selection
# ---------------------------------------------------------------------------

if ($text == 0) {
	if ($opt{textonly}) {
		# --textonly forces the text interface even when Curses::UI is
		# available, so skip loading it.
		$text = 1;
		}
	else {
		eval { require Curses::UI; Curses::UI->import() };
		if ($@) {
			print "$nocurseslabel\n";
			exit(1);
			}
		}
	}

if ($text == 1) {
	$SIG{INT} = sub {
		if ($have_readkey) { ReadMode('normal'); }
		print "\e[?25h\n";
		print "Luminum Server setup aborted.\n\n";
		exit(0);
		};
	apply_detected_defaults();
	print "\e[?25l";
	system("clear");
	print "$mainlabel\n\n";
	print "$introlabel\n\n";
	print "$breaklabel\n\n";
	print "Press ENTER to continue...";
	<STDIN>;

	print "\e[?25h";
	system("clear");
	print "$mainlabel\n\n";

	# Server role: the first section after the intro. Only the primary
	# server is installable today - a secondary or page server
	# terminates the installer (the functionality is not built yet).
	print "Server Role\n\n";
	print "Define the role of this Luminum server installation:\n\n";
	print "[1] Primary Luminum Server\n";
	print "[2] Secondary Luminum Server\n";
	print "[3] Luminum Page Server\n\n";
	my $role = "";
	while ($role ne "1" && $role ne "2" && $role ne "3") {
		print "$badoplabel: $role\n\n" if $role ne "";
		print "(1|2|3) [1]: ";
		$role = <STDIN>;
		$role = "" unless defined $role;
		chomp($role);
		$role = "1" if $role eq "";
		}
	unless ($role eq "1") {
		print "The " . ($role eq "2" ? "Secondary Luminum Server" : "Luminum Page Server")
			. " functionality is not yet available. The installer will now terminate.\n\n";
		exit 0;
		}

	if (-e "$opt{install_root}/config/broker.conf") {
		print "$existlabel\n";
		print "- ";
		print color('bold blue');
		print "$opt{install_root}/config/broker.conf\n\n";
		print color('reset');
		print "$rconflabel\n\n";
		my $useconf = "";
		while (lc($useconf) ne lc($reconfsc) && lc($useconf) ne lc($newconfsc)) {
			print "$badoplabel: $useconf\n\n" if $useconf ne "";
			$useconf = "";
			print "[$reconfsc|$newconfsc]: ";
			$useconf = <STDIN>;
			chomp($useconf);
			}
		}

	my %v = collect_params_text();
	my %c = collect_cert_text(detect_existing_cert());
	print "\nReview:\n";
	print "  Install root:  $v{install_root}\n";
	print "  Server host:   $v{shost}\n";
	print "  Broker:        $v{laddr}:$v{lport}\n";
	print "  Direct Connect: port $v{dcport}\n";
	print "  Web console:   port $v{wport}\n";
	print "  Certificate:   " . certdescription(\%c) . "\n";
	print "Proceed with installation? [y/N]: ";
	my $ans = <STDIN>;
	chomp($ans);
	exit 0 unless lc($ans) eq "y" || lc($ans) eq "yes";
	print "\e[?25l";
	runinstaller(buildparams(%v, \%c));
	exit 0;
	}

# ---------------------------------------------------------------------------
# Curses mode
# ---------------------------------------------------------------------------

$Text::Wrap::columns = 70;
apply_detected_defaults();
my $cui = new Curses::UI(-color_support => 1, -intellidraw => 1);
# Input fields are drawn on a dark gray background so they stand out from
# the white dialog; the terminal's default foreground is a light gray that
# blends into the white. define_color allocates a custom palette slot (needs
# a >8-color terminal; on an 8-color terminal ncurses maps the RGB value to
# the nearest available color). If color support is off the name simply
# resolves to the default color.
if (my $co = $cui->color) {
	# Curses::UI::Color seeds its custom-color counter at 7, which is the
	# built-in white slot, so the first define_color would clobber white.
	# Bump it to 8 so darkgray gets a fresh palette slot.
	$co->{ccount} = 8 if ($co->{ccount} // 0) < 8;
	$co->define_color('darkgray', 400, 400, 400);
	}
$cui->set_binding(sub { print "\e[?25h"; exit(0); }, "\cC");

$win = $cui->add('base', 'Window');
$label = $win->add('setuplabel', 'Label',
	-bg	=> "blue",
	-text	=> "$mainlabel",
	-bold	=> 1,
	-width	=> -1,
	-height	=> -1,
	);
$label->draw;

my $cancelAction = sub {
	if ($changed == 1) {
		my $warnwin = $win->add('warndialog', 'Window',
			-centered	=> 1,
			-width		=> 68,
			-height		=> 12,
			-bg		=> 'white',
			-fg		=> 'black',
			-border		=> 1,
			-bfg		=> 'black',
			-bbg		=> 'white',
			);
		$warnwin->add('warnlabel', 'Label',
			-width		=> -1,
			-height		=> -1,
			-fg		=> 'black',
			-padleft	=> 2,
			-padright	=> 2,
			-padtop		=> 1,
			-text		=> wrap('', '', $cancelwarnlabel),
			);
		my $warnbuttons = $warnwin->add('warnbuttons', 'Buttonbox',
			-buttons => [ {
				-label		=> $nobutton,
				-value		=> "no",
				-shortcut	=> $nobsc,
				-onpress	=> sub { $win->delete('warndialog'); $win->draw(); },
				},
			{
				-label		=> $yesbutton,
				-value		=> "yes",
				-shortcut	=> $yesbsc,
				-onpress	=> sub { print "\e[?25h"; exit(0); },
				} ],
			-fg		=> "black",
			-buttonalignment=> "right",
			-x		=> 2,
			-ipadright	=> 3,
			-y		=> 8,
			-selected	=> 0,
			);
		$warnbuttons->focus();
		}
	else {
		print "\e[?25h"; exit(0);
		}
	};

# Parameter dialog: collects install values. Field widgets are kept in
# %pentry (name => TextEntry) so the Install handler can read them with
# ->get(). An optional $defaults hash pre-fills the entries (used when
# retrying after a failed install).
#
my %pentry;
my $perr;
my $paramsref;
my $doInstall;
my $showCertDialog;
my $showRoleDialog;

my $paramAction = sub {
	# The pressed button is passed in as the argument; the field values
	# come from the widgets stored in %pentry.
	my %v;
	for my $name (keys %pentry) {
		my $val = $pentry{$name}->get();
		$v{$name} = defined $val ? $val : "";
	}
	$perr->text("") if $perr;
	unless ($v{shost} ne "" && $v{laddr} ne "") {
		$perr->text("Server hostname and listener address are required.") if $perr;
		return;
	}
	my $emailwarn;
	if ($v{adminemail} eq "") {
		$emailwarn = $emailreqlabel;
		}
	elsif (!valid_email($v{adminemail})) {
		$emailwarn = $emailinvlabel;
		}
	if (defined $emailwarn) {
		my $w = $win->add('emailwarndialog', 'Window',
			-centered	=> 1,
			-width		=> 68,
			-height		=> 12,
			-bg		=> 'white',
			-fg		=> 'black',
			-border		=> 1,
			-bfg		=> 'black',
			-bbg		=> 'white',
			);
		# The label's usable width is 62 (dialog 68 minus border and
		# padding); wrap narrower than that or long lines clip.
		local $Text::Wrap::columns = 60;
		$w->add('emailwarnlabel', 'Label',
			-width		=> -1,
			-height		=> -1,
			-fg		=> 'black',
			-padleft	=> 2,
			-padright	=> 2,
			-padtop		=> 1,
			-text		=> wrap('', '', $emailwarn),
			);
		my $wb = $w->add('emailwarnbuttons', 'Buttonbox',
			-buttons => [ {
				-label		=> $okbutton,
				-value		=> "ok",
				-shortcut	=> "O",
				-onpress	=> sub { $win->delete('emailwarndialog'); $win->draw(); },
				} ],
			-fg		=> "black",
			-buttonalignment=> "right",
			-x		=> 2,
			-ipadright	=> 3,
			-y		=> 8,
			-selected	=> 1,
			);
		$wb->focus();
		return;
		}
	if ($v{adminpass} eq "") {
		my $w = $win->add('passwarndialog', 'Window',
			-centered	=> 1,
			-width		=> 68,
			-height		=> 12,
			-bg		=> 'white',
			-fg		=> 'black',
			-border		=> 1,
			-bfg		=> 'black',
			-bbg		=> 'white',
			);
		$w->add('passwarnlabel', 'Label',
			-width		=> -1,
			-height		=> -1,
			-fg		=> 'black',
			-padleft	=> 2,
			-padright	=> 2,
			-padtop		=> 1,
			-text		=> wrap('', '', $genpasslabel),
			);
		my $wb = $w->add('passwarnbuttons', 'Buttonbox',
			-buttons => [ {
				-label		=> $nobutton,
				-value		=> "no",
				-shortcut	=> $nobsc,
				-onpress	=> sub { $win->delete('passwarndialog'); $win->draw(); },
				},
			{
				-label		=> $yesbutton,
				-value		=> "yes",
				-shortcut	=> $yesbsc,
				-onpress	=> sub {
					$win->delete('passwarndialog');
					$paramsref = \%v;
					$win->delete('paramdialog');
					$win->draw();
					$showCertDialog->();
					},
				} ],
			-fg		=> "black",
			-buttonalignment=> "right",
			-x		=> 2,
			-ipadright	=> 3,
			-y		=> 8,
			-selected	=> 0,
			);
		$wb->focus();
		return;
		}
	$paramsref = \%v;
	$win->delete('paramdialog');
	$win->draw();
	$showCertDialog->();
	};

my $showParamDialog = sub {
	my ($defaults) = @_;
	$defaults ||= {};
	$changed = 1;
	my $dlg = $win->add('paramdialog', 'Window',
		-centered	=> 1,
		-width		=> 78,
		-height		=> 22,
		-bg		=> 'white',
		-fg		=> 'black',
		-border		=> 1,
		-bfg		=> 'black',
		-bbg		=> 'white',
		);
	$dlg->add('p_title', 'Label',
		-text => "Installation Parameters", -bold => 1,
		-x => 2, -y => 1,
		);
	my @fields = (
		['install_root', "Installation Root", $defaults->{install_root} // $opt{install_root}],
		['shost',        "Server Hostname",   $defaults->{shost}        // $opt{shost}],
		['laddr',        "Listener Address",  $defaults->{laddr}        // $opt{laddr}],
		['lport',        "Listener Port",     $defaults->{lport}        // ($opt{lport} || "10465")],
		['dcport',       "Direct Connect Port", $defaults->{dcport}      // ($opt{dcport} || "10550")],
		['wport',        "Web Console Port",  $defaults->{wport}        // ($opt{wport} || "443")],
		['dbsocket',     "Database Socket",   $defaults->{dbsocket}     // $opt{dbsocket}],
		['dbadmin',      "DB Admin User",     $defaults->{dbadmin}      // $opt{dbadmin} // "root"],
		['dbadminpass',  "DB Admin Password", $defaults->{dbadminpass}  // $opt{dbadminpass} // ""],
		['dbpass',       "App DB Password",   $defaults->{dbpass}       // $opt{dbpass} // ""],
		['adminpass',    "Lumadmin Password", $defaults->{adminpass} // $opt{adminpass} // ""],
		['adminemail',   "Admin Email",       $defaults->{adminemail}   // $opt{adminemail}],
	);
	my $y = 3;
	for my $f (@fields) {
		$dlg->add($f->[0] . "_l", 'Label',
			-text => $f->[1], -width => 20, -height => 1,
			-x => 2, -y => $y,
			);
		my %eopts = (
			-text => (defined $f->[2] ? $f->[2] : ""),
			-width => 46,
			-x => 24, -y => $y,
			-fg => 'white',
			-bg => 'darkgray',
			-homeonblur => 0,
			);
		my $wtype = $f->[0] =~ /pass$/ ? 'PasswordEntry' : 'TextEntry';
		$pentry{$f->[0]} = $dlg->add($f->[0], $wtype, %eopts);
		$pentry{$f->[0]}->cursor_to_end() if length $eopts{-text};
		$y++;
		}
	$perr = $dlg->add('p_err', 'Label',
		-text => "", -fg => 'red', -width => -1, -height => 1,
		-x => 2, -y => 15,
		);
	my $buttons = $dlg->add('p_buttons', 'Buttonbox',
		-buttons => [ {
			-label		=> $exitbutton,
			-value		=> "cancel",
			-shortcut	=> $exitbsc,
			-onpress	=> $cancelAction,
			},
		{
			-label		=> $backbutton,
			-value		=> "back",
			-shortcut	=> $backbsc,
			-onpress	=> sub {
				$win->delete('paramdialog');
				$win->draw();
				$showRoleDialog->();
				},
			},
		{
			-label		=> $nextbutton,
			-value		=> "next",
			-shortcut	=> $nextbsc,
			-onpress	=> $paramAction,
			} ],
		-fg		=> "black",
		-buttonalignment => "right",
		-x		=> 2,
		-ipadright	=> 3,
		-y		=> 18,
		-selected	=> 2,
		);
	$pentry{install_root}->focus();
	};

# Run the installer and report the result in a dialog. Called from within
# the main mainloop; the status dialog is drawn, the installer runs
# (blocking, output captured), then the result replaces the status text.
# Any failure - including an unexpected die from the installer - is shown
# in the dialog instead of killing the wizard.
#
$doInstall = sub {
	my %params = @_;
	# The installer output is captured into a persistent log file below,
	# so the printed completion summary must not carry the password; the
	# result dialog still gets the full summary via run()'s return value.
	$params{redact_log} = 1;
	# Current progress, tracked so the deps dialog (below) can redraw the
	# status bar after it closes - the dialog's draw erases the manually
	# drawn bar, and nothing redraws it until the next step fires.
	my $cur_n = 0;
	my $cur_total = 11;
	# Declared here (assigned further down) so the deps dialog closure can
	# reference them; it runs only during the install, after both are set.
	my $status;
	my $drawbar;
	# Offer to install missing dependencies before the installer fails
	# (Setup.pm detects them before any file is written). The callback
	# runs inside the installer, which blocks the mainloop, so the
	# dialog pumps events itself until a button is pressed.
	$params{deps_offer} = sub {
		my ($missing) = @_;
		# $doInstall has redirected fd 1/2 to the capture file (so the
		# installer and its children cannot paint over the screen), but
		# ncurses draws on fd 2 - anything drawn from here until the
		# redirect is restored would go into the capture file, leaving
		# the user staring at the last frame. Point both fds back at
		# the controlling terminal for the duration of the dialog.
		my $tty;
		my $saved1;
		my $saved2;
		my $swapped = open($tty, "+<", "/dev/tty")
			&& open($saved1, ">&1")
			&& open($saved2, ">&2")
			&& POSIX::dup2(fileno($tty), 1) == 1
			&& POSIX::dup2(fileno($tty), 2) == 2;
		my $text = "The following dependencies are missing:\n\n";
		$text .= "  $_\n" for @$missing;
		$text .= "\nInstall them now with the system package manager, or cancel the installation?";
		local $Text::Wrap::columns = 64;
		$text = wrap('', '', $text);
		my $dlg = $win->add('depsdialog', 'Window',
			-centered => 1, -width => 74, -height => 18,
			-bg => 'white', -fg => 'black', -border => 1,
			-bfg => 'black', -bbg => 'white',
			);
		$dlg->add('depslabel', 'Label',
			-text => $text, -width => -1, -height => -1,
			-x => 2, -y => 2,
			);
		my $choice;
		my $depsbuttons = $dlg->add('depsbuttons', 'Buttonbox',
			-buttons => [ {
				-label => " Cancel ", -value => "cancel", -shortcut => "C",
				-onpress => sub { $choice = 0; $win->delete('depsdialog'); $win->draw(); },
				},
			{
				-label => " Install ", -value => "install", -shortcut => "I",
				-onpress => sub { $choice = 1; $win->delete('depsdialog'); $win->draw(); },
				} ],
			-fg => "black", -buttonalignment => "right",
			-x => 2, -ipadright => 3, -y => 14, -selected => 1,
			);
		$depsbuttons->focus();
		$win->draw();
		# The installer blocks the mainloop while this callback runs,
		# so pump single events until a button is pressed. Pump through
		# the app with no target, exactly like the mainloop does: the
		# app-level bindings (Ctrl-C) are consulted, and the key is
		# delegated on to the focused widget (the dialog's buttonbox).
		while (!defined $choice) {
			$cui->do_one_event();
			}
		# The dialog's draw erased the status dialog's manually drawn
		# progress bar; redraw it now (the fds are still on the tty here)
		# so the bar persists while the installer continues.
		$status->draw();
		$drawbar->($cur_n, $cur_total);
		if ($swapped) {
			POSIX::dup2(fileno($saved1), 1);
			POSIX::dup2(fileno($saved2), 2);
			close($saved1);
			close($saved2);
			close($tty);
			}
		return $choice;
		};
	# The database admin account may have no stored password (e.g.
	# MariaDB's unix_socket root); offer to set it to the supplied DB
	# Admin Password. Same tty/fd dance as the deps dialog above.
	$params{adminpw_offer} = sub {
		my ($dbadmin) = @_;
		my $tty;
		my $saved1;
		my $saved2;
		my $swapped = open($tty, "+<", "/dev/tty")
			&& open($saved1, ">&1")
			&& open($saved2, ">&2")
			&& POSIX::dup2(fileno($tty), 1) == 1
			&& POSIX::dup2(fileno($tty), 2) == 2;
		my $text = "The database $dbadmin account has no password set.\n\nSet the $dbadmin password to the Database Admin Password you provided?";
		local $Text::Wrap::columns = 64;
		$text = wrap('', '', $text);
		my $dlg = $win->add('rootpwdialog', 'Window',
			-centered => 1, -width => 78, -height => 14,
			-bg => 'white', -fg => 'black', -border => 1,
			-bfg => 'black', -bbg => 'white',
			);
		$dlg->add('rootpwlabel', 'Label',
			-text => $text, -width => -1, -height => -1,
			-x => 2, -y => 2,
			);
		my $choice;
		my $rootpwbuttons = $dlg->add('rootpwbuttons', 'Buttonbox',
			-buttons => [ {
				-label => " Leave ", -value => "leave", -shortcut => "L",
				-onpress => sub { $choice = 0; $win->delete('rootpwdialog'); $win->draw(); },
				},
			{
				-label => " Set ", -value => "set", -shortcut => "S",
				-onpress => sub { $choice = 1; $win->delete('rootpwdialog'); $win->draw(); },
				} ],
			-fg => "black", -buttonalignment => "right",
			-x => 2, -ipadright => 3, -y => 10, -selected => 1,
			);
		$rootpwbuttons->focus();
		$win->draw();
		while (!defined $choice) {
			$cui->do_one_event();
			}
		# The dialog's draw erased the status dialog's manually drawn
		# progress bar; redraw it now (the fds are still on the tty here)
		# so the bar persists while the installer continues.
		$status->draw();
		$drawbar->($cur_n, $cur_total);
		if ($swapped) {
			POSIX::dup2(fileno($saved1), 1);
			POSIX::dup2(fileno($saved2), 2);
			close($saved1);
			close($saved2);
			close($tty);
			}
		return $choice;
		};
	$status = $win->add('statusdialog', 'Window',
		-centered => 1, -width => 74, -height => 24,
		-bg => 'white', -fg => 'black', -border => 1,
		-bfg => 'black', -bbg => 'white',
		);
	# Explicit -width/-height on every label here: a label with -1/-1
	# spans the whole parent canvas, and Curses::UI draws the last-added
	# child first - so a full-canvas label would paint over the ones
	# added after it (there is no focused widget in this dialog to be
	# spliced to the top of the draw order).
	$status->add('statuslabel', 'Label',
		-text => "Running installation",
		-bold => 1,
		-width => 40, -height => 1,
		-x => 2, -y => 2,
		);
	$status->add('steplabel', 'Label',
		-text => $startlabel,
		-width => 40, -height => 1,
		-x => 2, -y => 9,
		);
	$status->draw;

	# Progress bar: a black track across the full window width (minus a
	# few characters of padding on each side), a dark gray fill, and the
	# percentage completed centered on the bar itself. Curses::UI has no
	# progress widget, so it is drawn directly on the dialog's canvas
	# screen AFTER each $status->draw() - the window draw erases the whole
	# window, so the bar cannot be a child widget or drawn before it. The
	# pairs come from the app's color object; darkgray is the same custom
	# 400,400,400 the input fields use.
	my $barscr = $status->{"-canvasscr"};
	my $barx = 2;
	my $bary = 11;
	my $barw = 68;
	my $barco = $cui->color;
	my $pair_track   = $barco ? $barco->get_color_pair('black', 'black') : undef;
	# The fill is darkgray as a BACKGROUND (black-on-darkgray), not a
	# foreground: on some terminals the custom darkgray renders correctly as
	# a background but not as a foreground on black (the fill then reads as
	# an empty track while the percentage's darkgray background shows gray).
	my $pair_fill    = $barco ? $barco->get_color_pair('black', 'darkgray') : undef;
	my $pair_txt     = $barco ? $barco->get_color_pair('white', 'black') : undef;
	my $pair_txtfill = $barco ? $barco->get_color_pair('white', 'darkgray') : undef;
	# Fill attribute: dark gray. With more than 8 colors the custom darkgray
	# slot is used. On an 8-color terminal that palette slot does not exist,
	# so ncurses approximates the pair to black-on-black - an invisible fill.
	# Dim white is used there instead: it reads as gray where the terminal
	# supports dim and as plain white where it does not, so the bar is never
	# invisible.
	my $ncolors = 0;
	if ($barco) {
		# $Curses::COLORS is a tied package variable (the terminal's color
		# count); the fully-qualified read trips the "used only once"
		# warning, so it is silenced for this expression.
		$ncolors = do { no warnings 'once'; $Curses::COLORS || 0 };
		}
	my $fillattr;
	if ($barco && $ncolors > 8) {
		$fillattr = Curses::COLOR_PAIR($pair_fill);
		}
	elsif ($barco) {
		$fillattr = Curses::A_DIM() | Curses::COLOR_PAIR($pair_txt);
		}
	else {
		$fillattr = Curses::A_REVERSE();
		}
	$drawbar = sub {
		my ($n, $total) = @_;
		my $fill = int(($n / $total) * $barw + 0.5);
		$fill = $barw if $fill > $barw;
		my $pct = int(($n / $total) * 100 + 0.5);
		# Track: black across the full width.
		if (defined $pair_track) {
			$barscr->attron(Curses::COLOR_PAIR($pair_track));
			$barscr->addstr($bary, $barx, " " x $barw);
			$barscr->attroff(Curses::COLOR_PAIR($pair_track));
			}
		else {
			$barscr->addstr($bary, $barx, " " x $barw);
			}
		# Fill: dark gray (see $fillattr for the 8-color fallback).
		if ($fill > 0) {
			$barscr->attron($fillattr);
			$barscr->addstr($bary, $barx, " " x $fill);
			$barscr->attroff($fillattr);
			}
		# Percentage centered on the bar; each character's background
		# follows the fill under it.
		my $pstr = "$pct%";
		my $px = $barx + int(($barw - length($pstr)) / 2);
		my $i = 0;
		for my $ch (split(//, $pstr)) {
			my $attr;
			if (defined $pair_txt || defined $pair_txtfill) {
				my $pair = (($px + $i) < ($barx + $fill) && defined $pair_txtfill)
					? $pair_txtfill : $pair_txt;
				$attr = Curses::COLOR_PAIR($pair);
				}
			else {
				$attr = Curses::A_REVERSE();
				}
			$barscr->attron($attr);
			$barscr->addstr($bary, $px + $i, $ch);
			$barscr->attroff($attr);
			$i++;
			}
		$barscr->noutrefresh();
		Curses::doupdate();
		};
	$drawbar->(0, 11);

	# The installer reports each step through the progress callback, which
	# updates the step text and the bar and redraws. While the installer
	# runs, fd 1/2 point at the log file (so the installer and its children
	# cannot paint over the screen), but ncurses draws on fd 2 - so each
	# redraw swaps both fds back to the controlling terminal and restores
	# them, exactly like the deps dialog does.
	my $tty;
	my $fh;
	my $steplabel = $status->getobj('steplabel');
	$params{progress} = sub {
		my ($n, $total, $text) = @_;
		$cur_n = $n;
		$cur_total = $total;
		# The step texts are the installer's English keys; the wizard
		# displays them in the selected language.
		$text = $steptrans->{$text} if exists $steptrans->{$text};
		$steplabel->text($text);
		if (defined fileno($tty)) {
			POSIX::dup2(fileno($tty), 1);
			POSIX::dup2(fileno($tty), 2);
			$status->draw();
			$drawbar->($n, $total);
			POSIX::dup2(fileno($fh), 1);
			POSIX::dup2(fileno($fh), 2);
			}
		else {
			$status->draw();
			$drawbar->($n, $total);
			}
		};

	# Write the full installer output to a log file in the current working
	# directory so the user has a persistent record to inspect after the
	# (transient) status dialog closes. Raw stdout/stderr would corrupt the
	# curses screen, so it is captured at the file-descriptor level. Fall
	# back to /tmp if the CWD is not writable.
	my $logpath = (getcwd() || ".") . "/luminum-setup.log";
	my $rc;
	my $summary = "";
	my $runerr = "";
	my $logok = 0;
	{
		if (open($fh, ">", $logpath)) {
			$logok = 1;
			}
		else {
			$logpath = "/tmp/luminum-setup-out.$$";
			if (open($fh, ">", $logpath)) { $logok = 1; }
			else { $runerr = "cannot open log file: $!"; }
			}
		if ($logok) {
			# Redirect at the file-descriptor level, not just via
			# select(): child processes (the start/stop scripts, openssl,
			# systemctl, ...) inherit fd 1/2 and would otherwise paint
			# over the curses screen. The original fds are saved with
			# dup2 onto explicitly free fds - open(FH, "<&=", 1) cannot
			# be used: it aliases fd 1 itself instead of copying it, so
			# the "saved" handle would follow the redirect.
			my $saveout;
			my $saveerr;
			if (open($saveout, "+<", "/dev/null")
				&& open($saveerr, "+<", "/dev/null")
				&& fileno($saveout) > 2
				&& fileno($saveerr) > 2
				&& POSIX::dup2(1, fileno($saveout)) == fileno($saveout)
				&& POSIX::dup2(2, fileno($saveerr)) == fileno($saveerr)
				&& POSIX::dup2(fileno($fh), 1) == 1
				&& POSIX::dup2(fileno($fh), 2) == 2) {
				# The progress callback redraws ncurses (fd 2) from inside
				# the blocked run; it needs a handle to the controlling
				# terminal to swap in around each draw.
				open($tty, "+<", "/dev/tty") or $tty = undef;
				my ($s, $r) = eval { Luminum::Setup::run(%params) };
				$summary = $s if defined $s;
				$rc = $r;
				$runerr = $@ if $@;
				POSIX::dup2(fileno($saveout), 1);
				POSIX::dup2(fileno($saveerr), 2);
				close($tty) if defined fileno($tty);
				}
			close($saveout) if defined fileno($saveout);
			close($saveerr) if defined fileno($saveerr);
			close($fh);
			}
		else {
			my ($s, $r) = eval { Luminum::Setup::run(%params) };
			$summary = $s if defined $s;
			$rc = $r;
			$runerr = $@ if $@;
			}
		}
	$rc = 1 unless defined $rc;

	$status->delete('statuslabel');
	$status->delete('steplabel');
	# The manually drawn progress bar needs no deletion: the window draw
	# below erases the whole window before the result label is painted.
	my $msg;
	if ($rc == 0) {
		$msg = "Installation Successful\n\n" . $summary
			. "\n\nFull log: $logpath";
		}
	elsif ($logok) {
		$msg = "Installation Failed\n\nSee $logpath for details.";
		}
	else {
		$msg = "Installation Failed\n\n$runerr";
		}
	{
		local $Text::Wrap::columns = 68;
		$msg = wrap('', '', $msg);
		}
	$status->add('statuslabel', 'Label',
		-text => $msg,
		-width => -1, -height => -1,
		-fg => ($rc == 0 ? 'black' : 'red'),
		-x => 2, -y => 2,
		);
	my @sbuttons = ($rc == 0
		? ( { -label => " OK ", -value => "ok",
			-onpress => sub { print "\e[?25h"; exit(0); } } )
		: ( { -label => " Retry ", -value => "retry",
			-onpress => sub {
				my %again = %$paramsref;
				$win->delete('statusdialog');
				$win->draw();
				$showParamDialog->(\%again);
				} },
		  { -label => " Exit ", -value => "exitfail",
			-onpress => sub { print "\e[?25h"; exit(1); } } ));
	$status->add('statusbuttons', 'Buttonbox',
		-buttons => \@sbuttons,
		-fg => "black",
		-buttonalignment => "right",
		-x => 2, -y => 19,
		-ipadright => 3,
		-selected => 0,
		);
	$status->draw;
	$status->getobj('statusbuttons')->focus();
	};

# Certificate dialogs: the first screen chooses how the server
# certificate/key are obtained; if the choice needs existing files
# (generate from an existing key, or import) a second screen collects
# the paths and passphrase.
#
my $cradio;
my $cusecert;
my $cusekey;
my $cerr;
my $cfsel;
my $cfcert;
my $cfkey;
my $cfpass;
my $cferr;
my $showCertFilesDialog;

my $certNextAction = sub {
	my $sel = $cradio->get();
	unless (defined $sel && $sel ne "") {
		$cerr->text($certnonsel);
		return;
		}
	$win->delete('certdialog');
	$win->draw();
	if ($sel eq "use") {
		# Reuse the previous install's certificate/key. The installed
		# key is always unencrypted (install_key decrypts on install),
		# so no passphrase is needed. preserve_signing keeps the
		# installed Ed25519 signing keypair, so existing clients keep
		# verifying signatures.
		$doInstall->(buildparams(%$paramsref,
			{ mode => "import", cert => $cusecert, key => $cusekey,
			  keypass => "", preserve_signing => 1 }));
		}
	elsif ($sel eq "gen") {
		$doInstall->(buildparams(%$paramsref,
			{ mode => "generate", keymode => "new" }));
		}
	else {
		$showCertFilesDialog->($sel);
		}
	};

my $certBackAction = sub {
	$win->delete('certdialog');
	$win->draw();
	$showParamDialog->($paramsref);
	};

$showCertFilesDialog = sub {
	my ($sel) = @_;
	$cfsel = $sel;
	$changed = 1;
	my $dlg = $win->add('certfiledialog', 'Window',
		-centered	=> 1,
		-width		=> 78,
		-height	=> 13,
		-bg		=> 'white',
		-fg		=> 'black',
		-border		=> 1,
		-bfg		=> 'black',
		-bbg		=> 'white',
		);
	$dlg->add('cf_title', 'Label',
		-text => $certtitle, -bold => 1,
		-x => 2, -y => 1,
		);
	my @fields = $sel eq "import"
		? ( ['cfcert', $certfilel, 'TextEntry',     3],
			['cfkey',  $keyfilel,  'TextEntry',     4],
			['cfpass', $keypassl,  'PasswordEntry', 5] )
		: ( ['cfkey',  $keyfilel,  'TextEntry',     3],
			['cfpass', $keypassl,  'PasswordEntry', 4] );
	for my $f (@fields) {
		$dlg->add($f->[0] . "_l", 'Label',
			-text => $f->[1], -width => 20, -height => 1,
			-x => 2, -y => $f->[3],
			);
		$dlg->add($f->[0], $f->[2],
			-text => "", -width => 46,
			-x => 24, -y => $f->[3],
			-fg => 'white', -bg => 'darkgray',
			-homeonblur => 0,
			);
		}
	$cfcert = $dlg->getobj('cfcert');
	$cfkey  = $dlg->getobj('cfkey');
	$cfpass = $dlg->getobj('cfpass');
	$cferr = $dlg->add('cf_err', 'Label',
		-text => "", -fg => 'red', -width => -1, -height => 1,
		-x => 2, -y => 7,
		);
	my $cfaction = sub {
		my %s = (mode => "generate", keymode => "new");
		if ($cfsel eq "import") {
			$s{mode} = "import";
			$s{cert} = $cfcert->get() || "";
			$s{key}  = $cfkey->get() || "";
			$s{keypass} = $cfpass->get() || "";
			unless ($s{cert} ne "" && $s{key} ne "") {
				$cferr->text($certerr);
				return;
				}
			}
		else {
			$s{keymode} = "existing";
			$s{key} = $cfkey->get() || "";
			$s{keypass} = $cfpass->get() || "";
			unless ($s{key} ne "") {
				$cferr->text($certerrkey);
				return;
				}
			}
		$cferr->text("");
		$win->delete('certfiledialog');
		$win->draw();
		$doInstall->(buildparams(%$paramsref, \%s));
		};
	my $cfbackaction = sub {
		$win->delete('certfiledialog');
		$win->draw();
		$showCertDialog->();
		};
	my $buttons = $dlg->add('cf_buttons', 'Buttonbox',
		-buttons => [ {
			-label		=> $exitbutton,
			-value		=> "cancel",
			-shortcut	=> $exitbsc,
			-onpress	=> $cancelAction,
			},
		{
			-label		=> $backbutton,
			-value		=> "back",
			-shortcut	=> $backbsc,
			-onpress	=> $cfbackaction,
			},
		{
			-label		=> " Install ",
			-value		=> "install",
			-shortcut	=> "I",
			-onpress	=> $cfaction,
			} ],
		-fg		=> "black",
		-buttonalignment => "right",
		-x		=> 2,
		-ipadright	=> 3,
		-y		=> 9,
		-selected	=> 1,
		);
	($cfcert || $cfkey)->focus();
	};

$showCertDialog = sub {
	$changed = 1;
	my ($excert, $exkey) = detect_existing_cert();
	$cusecert = $excert;
	$cusekey  = $exkey;
	my $dlg = $win->add('certdialog', 'Window',
		-centered	=> 1,
		-width		=> 78,
		-height	=> 13,
		-bg		=> 'white',
		-fg		=> 'black',
		-border		=> 1,
		-bfg		=> 'black',
		-bbg		=> 'white',
		);
	$dlg->add('c_title', 'Label',
		-text => $certtitle, -bold => 1,
		-x => 2, -y => 1,
		);
	if (defined $excert) {
		# Reconfigure: a previous install's certificate was found -
		# offer reuse or create-new instead of the standard options.
		$dlg->add('c_found', 'Label',
			-text => $excert,
			-x => 2, -y => 2,
			);
		$cradio = $dlg->add('c_radio', 'Radiobuttonbox',
			-values => ["use", "gen"],
			-labels => {
				use => $certuseexisting,
				gen => $certgen,
				},
			-selected => 0,
			-x => 2, -y => 3, -height => 2,
			);
		$dlg->add('c_cawarn', 'Label',
			-text => wrap('', '', $certnewcawarn),
			-x => 2, -y => 6, -height => 2,
			);
		}
	else {
		# -height is mandatory: an auto-height listbox takes ALL remaining
		# parent rows, so its window would overlap the button row and erase
		# the buttons whenever the listbox is redrawn (i.e. while focused).
		$cradio = $dlg->add('c_radio', 'Radiobuttonbox',
			-values => ["gen", "genkey", "import"],
			-labels => {
				gen    => $certgen,
				genkey => $certgenkey,
				import => $certimport,
				},
			-selected => 0,
			-x => 2, -y => 3, -height => 3,
			);
		}
	$cerr = $dlg->add('c_err', 'Label',
		-text => "", -fg => 'red', -width => -1, -height => 1,
		-x => 2, -y => 7,
		);
	my $buttons = $dlg->add('c_buttons', 'Buttonbox',
		-buttons => [ {
			-label		=> $exitbutton,
			-value		=> "cancel",
			-shortcut	=> $exitbsc,
			-onpress	=> $cancelAction,
			},
		{
			-label		=> $backbutton,
			-value		=> "back",
			-shortcut	=> $backbsc,
			-onpress	=> $certBackAction,
			},
		{
			-label		=> $nextbutton,
			-value		=> "next",
			-shortcut	=> $nextbsc,
			-onpress	=> $certNextAction,
			} ],
		-fg		=> "black",
		-buttonalignment => "right",
		-x		=> 2,
		-ipadright	=> 3,
		-y		=> 9,
		# The radio box holds the initial focus; the first Tab moves focus
		# to this box, which should highlight the primary action (Next),
		# not Back.
		-selected	=> 2,
		);
	$cradio->focus();
	};

# After the role dialog: an existing install offers reconfigure / new
# config; a fresh install goes straight to the parameter dialog.
#
my $showConfOrParams = sub {
	if (-e "$opt{install_root}/config/broker.conf") {
		my $confwin = $win->add('confdialog', 'Window',
			-centered	=> 1,
			-width		=> 76,
			-height		=> 16,
			-bg		=> 'white',
			-fg		=> 'black',
			-border		=> 1,
			-bfg		=> 'black',
			-bbg		=> 'white',
			);
		$confwin->add('conflabel', 'Label',
			-width	=> -1,
			-height	=> -1,
			-fg		=> 'black',
			-padleft	=> 2,
			-padright	=> 2,
			-padtop		=> 1,
			-text	=> wrap('', '', "$existlabel\n\n  $opt{install_root}/config/broker.conf\n\n$rconflabel"),
			);
		my $confbuttons = $confwin->add('confbuttons', 'Buttonbox',
			-buttons => [ {
				-label		=> $exitbutton,
				-value		=> "exit",
				-shortcut	=> $exitbsc,
				-onpress	=> $cancelAction,
				},
			{
				-label		=> $newconfbutton,
				-value		=> "newconf",
				-shortcut	=> $newconfsc,
				-onpress	=> sub {
					$win->delete('confdialog');
					$win->draw();
					$showParamDialog->();
					},
				},
			{
				-label		=> $reconfbutton,
				-value		=> "reconf",
				-shortcut	=> $reconfsc,
				-onpress	=> sub {
					$win->delete('confdialog');
					$win->draw();
					$showParamDialog->();
					},
				} ],
			-fg		=> "black",
			-buttonalignment=> "right",
			-x		=> 2,
			-ipadright	=> 3,
			-y		=> 12,
			-selected	=> 2,
			);
		$confbuttons->focus();
		}
	else {
		$showParamDialog->();
		}
	};

# Server role dialog: the first section after the intro. Only the
# primary server is installable today - choosing a secondary or page
# server terminates the installer (the functionality is not built yet).
#
$showRoleDialog = sub {
	$changed = 1;
	my $dlg = $win->add('roledialog', 'Window',
		-centered	=> 1,
		-width		=> 78,
		-height	=> 13,
		-bg		=> 'white',
		-fg		=> 'black',
		-border		=> 1,
		-bfg		=> 'black',
		-bbg		=> 'white',
		);
	$dlg->add('r_title', 'Label',
		-text => "Server Role", -bold => 1,
		-x => 2, -y => 1,
		);
	$dlg->add('r_prompt', 'Label',
		-text => "Select the role of this Luminum Server:",
		-x => 2, -y => 3,
		);
	# -height is mandatory: an auto-height listbox takes ALL remaining
	# parent rows, so its window would overlap the button row and erase
	# the buttons whenever the listbox is redrawn (i.e. while focused).
	my $rradio = $dlg->add('r_radio', 'Radiobuttonbox',
		-values => ["primary", "secondary", "page"],
		-labels => {
			primary   => "Primary Luminum Server",
			secondary => "Secondary Luminum Server",
			page      => "Luminum Page Server",
			},
		-selected => 0,
		-x => 2, -y => 5, -height => 3,
		);
	my $rerr = $dlg->add('r_err', 'Label',
		-text => "", -fg => 'red', -width => -1, -height => 1,
		-x => 2, -y => 8,
		);
	my $rnext = sub {
		my $sel = $rradio->get();
		unless (defined $sel && $sel ne "") {
			$rerr->text("Please select a server role.");
			return;
		}
		$win->delete('roledialog');
		$win->draw();
		unless ($sel eq "primary") {
			print "\e[?25h";
			exit(0);
		}
		$showConfOrParams->();
		};
	my $buttons = $dlg->add('r_buttons', 'Buttonbox',
		-buttons => [ {
			-label		=> $exitbutton,
			-value		=> "cancel",
			-shortcut	=> $exitbsc,
			-onpress	=> $cancelAction,
			},
		{
			-label		=> $nextbutton,
			-value		=> "next",
			-shortcut	=> $nextbsc,
			-onpress	=> $rnext,
			} ],
		-fg		=> "black",
		-buttonalignment => "right",
		-x		=> 2,
		-ipadright	=> 3,
		-y		=> 9,
		-selected	=> 1,
		);
	$rradio->focus();
	};

$wizard = $win->add('welcdialog','Window',
	-centered	=> 1,
	-width		=> 76,
	-height		=> 18,
	-bg		=> 'white',
	-fg		=> 'black',
	-border		=> 1,
	-bfg		=> 'black',
	-bbg		=> 'white',
	);

$wizlabel = $wizard->add('wizlabel', 'Label',
	-width	=> -1,
	-height	=> -1,
	-fg		=> 'black',
	-padleft	=> 2,
	-padright	=> 2,
	-padtop		=> 1,
	-text	=> wrap('', '', $introlabel) . "\n\n" . wrap('', '', $breaklabel)
	);

$wizbuttons = $wizard->add('wizbuttons','Buttonbox',
	-buttons => [ {
		-label		=> $exitbutton,
		-value		=> "exit",
		-shortcut	=> $exitbsc,
		-onpress	=> $cancelAction,
		},
	{
		-label		=> $nextbutton,
		-value		=> "next",
		-shortcut	=> $nextbsc,
		-onpress	=> sub {
			$win->delete('welcdialog');
			$win->draw();
			$showRoleDialog->();
			},
		} ],
	-fg		=> "black",
	-buttonalignment=> "right",
	-x		=> 2,
	-ipadright	=> 3,
	-y		=> 14,
	-selected	=> 1,
	);

$wizbuttons->focus();

$cui->mainloop();

exit 0;
