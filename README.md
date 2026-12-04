# AWS tenta

Nordvik Fastigheter AB har en separat övningslösning baserad på tentans FAQ. Koden beskriver en WordPress portal i Stockholm. PDF:en innehåller Del A, designen för Del B och vad som måste kontrolleras för G och VG.

## Antaganden

| Val i labbet | Vad verksamhetsunderlaget behöver avgöra |
|---|---|
| Två tillgänglighetszoner och två webbinstanser som grund | Lägsta tillgänglighet, verklig trafik och kapacitet vid toppar |
| En databaszon på Free plan | Om databasen behöver tåla zonfel och vilka krav på återställning som gäller |
| En dags RDS backup, 14 dagar i S3 och sju dagars loggar | Lagringstid, dataklassning, krav på återställningspunkt och återställningstid |
| Publika adresser för webbinstansernas utgående trafik | Om Nordvik kräver privata webbsubnät och vilka utgående förbindelser som i så fall är tillåtna |
| HTTP för labbets testsida och HTTPS för administrativ åtkomst | Verkligt domännamn, certifikat och Nordviks routbara kontorsnät |

Lastbalanseraren är publik. Webbservrarna tar bara emot trafik från lastbalanserarens säkerhetsgrupp. RDS och EFS ligger i privata datanät utan väg till internet. Den privata nätlistan tillåter SQL, NFS och deras svar från VPC. Säkerhetsgrupperna begränsar åtkomsten ytterligare till en särskild klientgrupp. Databasen kräver TLS för WordPresskontot och EFS monteras med TLS.

Under labbet används den egna publika adressen med en mask på /32. FAQ:ns adress `198.51.100.0/24` är reserverad för dokumentation och används bara som exempel när bytet till Nordviks riktiga kontorsnät beskrivs. På labbets HTTP lyssnare blockeras administration och inloggning. Med en HTTPS lyssnare öppnas de vägarna bara för den konfigurerade adressen.

## Återskapa med CloudFormation

Förbered AWS CLI, PowerShell 7 och två befintliga IAM identiteter. Välj en stabil WordPressversion från WordPress officiella utgåvor. Fyll i en lokal kopia av `config.example.json` med korrekt mottagare, globalt unikt bucketnamn, identiteternas ARN och din publika IP. Konfigurationen kan innehålla privat epost och ska ligga utanför repot. Mallen skapar lösenord med Secrets Manager.

```powershell
python build.py
./deploy.ps1 -Configuration SOKVAG_TILL_LOKAL_CONFIG
python verify.py
```

Deployskriptet kontrollerar att Free plan är aktiv. En separat instans skapar WordPress på den delade filytan och skickar en signal till CloudFormation först efter den första backupen. Därefter startar webbgruppen. Target tracking läggs till när minst två mål är friska.

För HTTPS behöver `PortalName` och `CertificateArn` matcha ett verifierat domännamn och certifikat i samma region. Peka DNS namnet till lastbalanseraren innan HTTPS flödet testas. Parametern för zonredundant RDS finns i mallen. Deployskriptet använder en databaszon på Free plan.

Med ett separat labbcertifikat kan verifieringen använda `python verify.py --lab-ca LABBCERTIFIKAT.pem --admin-access allowed`. Den ansluter till lastbalanseraren med portalens värdnamn och verifierar certifikatet. Labbdomänen behöver då ingen publik DNS post.

## IAM

IT drift får läsa stackstatus, öppna en Session Manager session till förberedelseinstansen och läsa portalens administratörshemlighet från tillåten IP. Konsultrollen kan läsa den egna stacken och panelens definition. Den kan inte skriva resurser eller läsa backup och hemligheter. Befintliga identiteter måste själva vara behöriga att anta respektive roll.

Förberedelseinstansens roll får läsa de avsedda hemligheterna, montera EFS och skriva backup till ett visst S3 prefix. Webbrollens åtkomst gäller EFS, egna loggar och mätvärden i den egna namnrymden. Webbrollen får inga statiska AWS nycklar eller rätt att läsa databasens administratörshemlighet. WordPress använder ett eget databaskonto.

## Kontroller för G och VG

| Område | Vad som testas i AWS |
|---|---|
| Compute och lastbalansering | Portalens HTTP 200 och friska mål i två zoner. Publicera en fil och läs den efter ett instansbyte. |
| IAM | Anta rollerna separat. Läs en tillåten resurs. Kontrollera att konsultrollen nekas skrivning och läsning av hemligheter. |
| Nätverk | Prova direkt åtkomst till datalagret, tillåtna portar från webbgruppen och nekad administration från en annan adress. |
| Backup | Kör checksummekontrollen. Skapa en separat återställningsdatabas och prova att importera dumpen. |
| CloudWatch | Uppmätta värden för CPU, minne och disk. Kontrollera båda logggrupperna och larmhistorik. |
| VG · Skalning och fel | Skapa kontrollerad last mot den egna portalen. Kontrollera aktivitetshistoriken. Mät HTTP svar under instansförlust och verifiera att en ersättare blir frisk. |
| VG · Återskapning | Kör uppsättningen från tomt läge i en separat labbmiljö och spara utfallet. |

`verify.py` testar portalen, två zoner, databasens status och routning, backupernas checksumma, mätvärden och loggar. Om `EnableProbe` är aktiverat kan `python verify.py --probe` utlösa ett riktigt larm i den egna labbmiljön. Bekräfta SNS prenumerationen via mottagarens inkorg innan leveranstestet. Testvägen är avstängd som standard.

## Återställning och städning

Återställ backupen i ett separat privat databasschema och jämför tabeller och ett känt värde från portalen. Experimentera med syntetiska data. Kontrollera även att RDS kan återställas till en punkt i tiden inom den valda lagringstiden. Mät tiden och jämför med verksamhetens mål när de finns.

Ta bort labbstacken när arbetet är klart. CloudFormation behåller backupens bucket. Granska innehållet och ta bort just den tillfälliga bucketen när backupen får raderas. Kontrollera även om en databassnapshot skapades vid en ersättning. Automatiska backuper i labbet och fria krediter ersätter inte en kostnadsbedömning för produktion.

## Kontrollstatus

En driftsättning från tom miljö gick till `CREATE_COMPLETE`. Skalningspolicyn aktiverades med `UPDATE_COMPLETE`. Portalen, den privata databasen, backupen, loggarna och HTTP larmet verifierades i den nya miljön.

WordPress svarade över HTTPS med ett uttryckligen betrott labbcertifikat. Administration fungerade från labbadressen och gav HTTP 403 från förberedelseinstansen.

IT drift och konsultrollen antogs separat. Konsulten kunde läsa panelens definition och nekades åtkomst till portalens hemlighet. IAM Policy Simulator visade att de prövade skrivåtgärderna nekades.

Backupen i S3 klarade kontroll av checksumma och gick att återställa i ett separat databasschema. En delad fil på EFS lästes från flera webbinstanser. Lastpolicyn skalade från två till tre friska mål. Vid ett kontrollerat instansbyte lyckades alla 169 kontroller av startsidan.

CloudWatch tog emot CPU, minne, rotdisk och båda typerna av Apacheloggar. Sex HTTP 503 gav ett larm som gick från OK till ALARM och tillbaka till OK. Vid ett separat epostprov utlöste ett syntetiskt mätvärde samma typ av larm. CloudWatch körde larmåtgärden och SNS registrerade en levererad avisering till den bekräftade prenumerationen.

Parametern `SubscribeAlarmEmail` styr om en ny epostprenumeration skapas vid driftsättning. Den är på som standard. Vid en ren uppsättningskontroll kan den stängas av om epostleveransen redan testats separat.

Kontrollen gäller FAQ:n och de dokumenterade labbantagandena. Det fullständiga verksamhetsunderlaget behöver jämföras med designen. Den publika länken på rapportens första sida återstår till separat publicering.
