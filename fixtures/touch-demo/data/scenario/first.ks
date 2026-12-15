[showmenubutton][nowait]
*inicio
[font color=0x83E9D3 size=34 bold=true]ESTACIÓN CENTRAL    /    23:58[r][resetfont]
[font size=78 bold=true]Último tren[r][resetfont][r]
La estación lleva diez años cerrada.[r]
Esta noche acaba de llegar un tren.[r]
En tu bolsillo vibra un boleto de ida.
[glink name="start" text="Ver el boleto" x=110 y=636 width=672 height=124 size=44 color=0x83E9D3 font_color=0x10263A target="*boleto"]
[glink name="help" text="Cómo jugar" x=818 y=636 width=672 height=124 size=44 color=0x263958 target="*ayuda"]
[s]
*ayuda
[dialog type="alert" title="Controles" text="Desliza hacia abajo para abrir el menú y hacia arriba para leer el historial. Toca con dos dedos para ocultar el texto. Mantén pulsada una opción y suelta fuera para cancelar. Puedes guardar antes de elegir el final." label_ok="Entendido"]
[jump target="*inicio"]
*boleto
[font color=0x83E9D3 size=34 bold=true]BOLETO DE IDA    /    COCHE 12[r][resetfont]
[font size=64 bold=true]¿Quién viaja?[r][resetfont][r]
El boleto tiene un espacio para tu nombre.[r]
El destino está escrito con tu letra.
[edit name="f.viajero" initial="Alex" left=110 top=492 width=1380 height=112 size=46 maxchars=16]
[glink name="continue" text="Leer el destino" cm=false x=110 y=644 width=1380 height=124 size=44 color=0x83E9D3 font_color=0x10263A target="*anden"]
[s]
*anden
[commit][cm]
[font color=0x83E9D3 size=34 bold=true]ANDÉN 7    /    23:59[r][resetfont]
[font size=62 bold=true]Destino «Ayer»[r][resetfont][r]
Una voz al otro lado del cristal te llama.[r]
«[emb exp="f.viajero"], ¿volvemos a intentarlo?»[r]
Tienes un minuto para decidir.
[glink name="board" text="Subir al tren" x=110 y=636 width=672 height=124 size=44 color=0x83E9D3 font_color=0x10263A target="*ayer"]
[glink name="stay" text="Quedarme aquí" x=818 y=636 width=672 height=124 size=44 color=0x263958 target="*hoy"]
[s]
*ayer
[font color=0x83E9D3 size=34 bold=true]FINAL  1  /  2[r][resetfont]
[font size=62 bold=true]Un minuto antes[r][resetfont][r]
El tren te deja frente a tu antigua casa.[r]
Tu abuela aún está en la puerta.[r]
Esta vez te quedas a cenar.
[jump target="*fin"]
*hoy
[font color=0x83E9D3 size=34 bold=true]FINAL  2  /  2[r][resetfont]
[font size=62 bold=true]La primera llamada[r][resetfont][r]
El tren se va. Marcas el número de tu hermana.[r]
Después de diez años, por fin se te ocurre[r]
qué decirle. «¿Cenamos mañana?»
*fin
[glink name="retry" text="Elegir otra vez" x=110 y=636 width=672 height=124 size=44 color=0x83E9D3 font_color=0x10263A target="*anden"]
[glink name="home" text="Volver al inicio" x=818 y=636 width=672 height=124 size=44 color=0x263958 target="*inicio"]
[s]
