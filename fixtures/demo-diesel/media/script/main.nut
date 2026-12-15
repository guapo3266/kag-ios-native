// Demo clean-room de DieselCore: ejercita la API 2D sin recursos de terceros.
Import("System/util.nut");        // media/script/ implícito, sin distinguir mayúsculas
IncludeFile("compiled.nut");      // bytecode SCRP de 32 bits

local app = SQApp();
app.setWindowTitle("Demo Diesel");

gState <- { clicks = 0, saved = false, version = 1 }

local W = GetScreenWidth();
local H = GetScreenHeight();

bg <- SQSprite();
bg.create("media/image/bg.png");
bg.setScale(W / 256.0, H / 144.0);
bg.setPriority(0);

chara <- SQSprite();
chara.create("media/image/chara.png");
chara.setPriority(10);
chara.setPosition(Vector2D(-220, 140));
chara.move(120, 140, 900, 1);

// Datos WebP guardados con nombre .png: el empaquetador anota realFormat=webp.
button <- SQSprite();
button.create("media/image/button.png");
button.setPriority(20);
button.setPosition(Vector2D(W / 2 - 64, 360));
button.setClickable(true);

text <- SQText();
text.create("", 28, W - 160, 150);
text.setPriority(30);
text.setPosition(Vector2D(80, H - 170));
text.setFontColor(ColorF(1.0, 1.0, 1.0, 1.0));
text.setShadow(true, 2, 2);
text.print(UtilGreeting() + "<RUBY text=\"かんじ\">漢字</RUBY> x6 = " + Compiled(7));
text.setTypingSpeed(30);
text.beginType();

pulse <- SQAction1D();
pulse.push(0, 1.0);
pulse.push(600, 1.08);
pulse.push(1200, 1.0);
pulse.setBezier(true);
pulse.begin(true);

local len = CountTextLength("ab<RUBY text=\"かな\">漢字</RUBY>c");
if (len.text != 5 || len.ruby != 2) throw "CountTextLength";
if (CompiledTable.answer != 42) throw "bytecode";

local info = SQFile();
if (info.open("media/data/info.txt", "r") < 0) throw "SQFile";
gState.firstLine <- info.readString();
info.close();

function onButton() {
    local r = SQApp().showMessageBox("¿Guardar la partida?", "Demo Diesel", MB_YESNO);
    if (r == IDYES) {
        gState.clicks++;
        gState.saved = SerializeRootTable("demo/slot1.dat", gState, null, null);
        local back = {};
        DeserializeRootTable("demo/slot1.dat", back, null, null);
        print("demo-diesel: guardado clicks=" + back.clicks + "\n");
        bg.transition(600, "media/rule/wipe.png", 0.2, false);
    }
}

print("demo-diesel: ok\n");

while (true) {
    local s = pulse.getValue();
    button.setScale(s, s);
    if (button.isUp()) onButton();
    Suspend();
}
