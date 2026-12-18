# Perfil de login de coli (lo lee Brush como shell de login).
# Sin esto Brush usa su prompt por defecto (-brush-<version>$); antes el
# prompt "coli$" venia de la variable PS1 del entorno del servicio.
export PS1='\u@\h:\w\$ '
