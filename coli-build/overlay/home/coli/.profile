# Login profile for coli (read by Brush as the login shell).
# Without this Brush uses its default prompt (-brush-<version>$); before
# the "coli$" prompt came from the PS1 variable in the service environment.
export PS1='\u@\h:\w\$ '
