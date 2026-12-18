# ColiOS


Un sistema operativo experimental, hecho en Rust, pensado para servidores.
La idea es simple juntar proyectos opensource bajo un mismo OS. 
Coli hace referencia a colibri

![Colibrí Logo](logo.png)



## Actualmente 

- Arranca en QEMU: GRUB → kernel `hk` → `coli-init` → Horust.
- Login por consola con contraseña: usuario `coli`, clave `coli`.
- `sudo id` y `sudo -s` funcionan. Tu shell es Brush.
- Todo vive en RAM, al apagar se borra.


## Cómo probarlo

La guía de compilación está en [BUILD.md](BUILD.md).
Ya compilada puedes probar con : 

```bash
QEMU_SMP=1 ./03-run-qemu.sh --interactive
# login: coli  Password: coli
```

## Notas

- `hk` todavía no tiene devpts: usa `sudo -s`, no `sudo su`.
- Versiones exactas de cada pieza: `coli-build/pins.env`.



