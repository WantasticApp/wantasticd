// iPhone and iPad wording for the console keys that say "this Mac"
// (ios/APP_PLAN.md section 10.2). A `{device}` placeholder cannot replace
// "Mac" in the base catalog (French "ce Mac" but "cet iPhone"), but iPhone
// and iPad take the same article and endings in all five languages, so each
// language has one template here, filled with the device name to make the
// `<key>.iphone` and `<key>.ipad` entries. "iPhone" and "iPad" are not
// translated.

/// The keys with device variants.
let consoleDeviceKeys = [
    "signin.tunnelNote", "overview.thisMac", "overview.thisMacOther", "overview.thisMacShow",
    "devices.removeThisMacTitle", "devices.removeThisMacBody", "devices.removeThisMacConfirm", "devices.thisMac",
    "account.signOutNote", "accountDelete.doneMac",
]

private let deviceTemplates: [String: [String: String]] = [
    "en": [
        "signin.tunnelNote": "Signing in here opens the console. It does not change the account this DEVICE's VPN uses.",
        "overview.thisMac": "This DEVICE",
        "overview.thisMacOther": "This DEVICE's VPN belongs to another account.",
        "overview.thisMacShow": "Show this DEVICE",
        "devices.removeThisMacTitle": "Remove this DEVICE ({name})?",
        "devices.removeThisMacBody": "This is the DEVICE you are using. Removing it revokes its VPN keys: this DEVICE’s tunnel stops working and it leaves your network. This cannot be undone.",
        "devices.removeThisMacConfirm": "Remove this DEVICE",
        "devices.thisMac": "This DEVICE",
        "account.signOutNote": "Signing out of the console does not disconnect this DEVICE's VPN.",
        "accountDelete.doneMac": "This DEVICE's VPN was signed out, because this DEVICE was a device of the deleted account.",
    ],
    "fr": [
        "signin.tunnelNote": "Se connecter ici ouvre la console. Cela ne change pas le compte utilisé par le VPN de cet DEVICE.",
        "overview.thisMac": "Cet DEVICE",
        "overview.thisMacOther": "Le VPN de cet DEVICE appartient à un autre compte.",
        "overview.thisMacShow": "Afficher cet DEVICE",
        "devices.removeThisMacTitle": "Supprimer cet DEVICE ({name}) ?",
        "devices.removeThisMacBody": "C’est l’DEVICE que vous utilisez. Le supprimer révoque ses clés VPN : le tunnel de cet DEVICE cesse de fonctionner et il quitte votre réseau. Cette action est irréversible.",
        "devices.removeThisMacConfirm": "Supprimer cet DEVICE",
        "devices.thisMac": "Cet DEVICE",
        "account.signOutNote": "Se déconnecter de la console ne déconnecte pas le VPN de cet DEVICE.",
        "accountDelete.doneMac": "Le VPN de cet DEVICE a été déconnecté, car cet DEVICE était un appareil du compte supprimé.",
    ],
    "ar": [
        "signin.tunnelNote": "تسجيل الدخول هنا يفتح وحدة التحكم، ولا يغيّر الحساب الذي يستخدمه VPN هذا الـDEVICE.",
        "overview.thisMac": "هذا الـDEVICE",
        "overview.thisMacOther": "VPN هذا الـDEVICE تابع لحساب آخر.",
        "overview.thisMacShow": "عرض هذا الـDEVICE",
        "devices.removeThisMacTitle": "إزالة هذا الـDEVICE ({name})؟",
        "devices.removeThisMacBody": "هذا هو الـDEVICE الذي تستخدمه. إزالته تُلغي مفاتيح VPN الخاصة به: يتوقف نفق هذا الـDEVICE عن العمل ويغادر شبكتك. لا يمكن التراجع عن ذلك.",
        "devices.removeThisMacConfirm": "إزالة هذا الـDEVICE",
        "devices.thisMac": "هذا الـDEVICE",
        "account.signOutNote": "تسجيل الخروج من وحدة التحكم لا يفصل VPN هذا الـDEVICE.",
        "accountDelete.doneMac": "تم تسجيل خروج VPN هذا الـDEVICE، لأن هذا الـDEVICE كان جهازًا في الحساب المحذوف.",
    ],
    "es": [
        "signin.tunnelNote": "Iniciar sesión aquí abre la consola. No cambia la cuenta que usa la VPN de este DEVICE.",
        "overview.thisMac": "Este DEVICE",
        "overview.thisMacOther": "La VPN de este DEVICE pertenece a otra cuenta.",
        "overview.thisMacShow": "Mostrar este DEVICE",
        "devices.removeThisMacTitle": "¿Eliminar este DEVICE ({name})?",
        "devices.removeThisMacBody": "Es el DEVICE que estás usando. Eliminarlo revoca sus claves VPN: el túnel de este DEVICE deja de funcionar y sale de tu red. No se puede deshacer.",
        "devices.removeThisMacConfirm": "Eliminar este DEVICE",
        "devices.thisMac": "Este DEVICE",
        "account.signOutNote": "Cerrar la sesión de la consola no desconecta la VPN de este DEVICE.",
        "accountDelete.doneMac": "Se cerró la sesión de la VPN de este DEVICE, porque este DEVICE era un dispositivo de la cuenta eliminada.",
    ],
    "de": [
        "signin.tunnelNote": "Die Anmeldung hier öffnet die Konsole. Sie ändert nicht das Konto, das das VPN dieses DEVICEs verwendet.",
        "overview.thisMac": "Dieses DEVICE",
        "overview.thisMacOther": "Das VPN dieses DEVICEs gehört zu einem anderen Konto.",
        "overview.thisMacShow": "Dieses DEVICE zeigen",
        "devices.removeThisMacTitle": "Dieses DEVICE ({name}) entfernen?",
        "devices.removeThisMacBody": "Das ist das DEVICE, das Sie gerade verwenden. Wenn Sie es entfernen, werden seine VPN-Schlüssel widerrufen: Der Tunnel dieses DEVICEs funktioniert nicht mehr und es verlässt Ihr Netzwerk. Das kann nicht rückgängig gemacht werden.",
        "devices.removeThisMacConfirm": "Dieses DEVICE entfernen",
        "devices.thisMac": "Dieses DEVICE",
        "account.signOutNote": "Die Abmeldung von der Konsole trennt nicht das VPN dieses DEVICEs.",
        "accountDelete.doneMac": "Das VPN dieses DEVICEs wurde abgemeldet, weil dieses DEVICE ein Gerät des gelöschten Kontos war.",
    ],
]

/// `<key>.iphone` and `<key>.ipad` for every language.
let consoleDeviceCatalog: [String: [String: String]] = deviceTemplates.mapValues { templates in
    var out: [String: String] = [:]
    for (key, template) in templates {
        out[key + "." + ConsoleDevice.iphone.rawValue] = template.replacingOccurrences(of: "DEVICE", with: "iPhone")
        out[key + "." + ConsoleDevice.ipad.rawValue] = template.replacingOccurrences(of: "DEVICE", with: "iPad")
    }
    return out
}
