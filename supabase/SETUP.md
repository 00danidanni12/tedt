# Configuración de Supabase

1. En Supabase, desactiva el registro público en **Authentication → Settings**.
2. Ejecuta `setup.sql` desde **SQL Editor**.
3. En **Authentication → Users**, crea dos usuarios y confirma sus correos desde el panel:
   - Administrador: `micolmado.admin@example.com`; contraseña `PIN-ADMIN-` seguida de tu PIN de administrador.
   - Operador: `micolmado.operador@example.com`; contraseña `PIN-OPERADOR-` seguida de tu PIN de operador.

   Por ejemplo, si el PIN elegido fuera `1234`, la contraseña del usuario administrador sería `PIN-ADMIN-1234`. No compartas ni publiques los PIN. Usa la opción de confirmar usuario manualmente: las direcciones `example.com` son identificadores internos y no reciben correo.
4. Asigna los roles a esos dos usuarios en **SQL Editor**:

   ```sql
   insert into public.app_profiles (user_id, role)
   select id, 'admin'
   from auth.users
   where email = 'micolmado.admin@example.com'
   on conflict (user_id) do update set role = excluded.role;

   insert into public.app_profiles (user_id, role)
   select id, 'empleado'
   from auth.users
   where email = 'micolmado.operador@example.com'
   on conflict (user_id) do update set role = excluded.role;
   ```

5. Inicia sesión en la app seleccionando el perfil e introduciendo el PIN correspondiente. El primer acceso de administrador inicializa los datos compartidos; después podrá acceder el operador.

Los PIN no están guardados en el código de la app; Supabase Auth verifica la contraseña y almacena su hash. Como son PIN compartidos por rol, quienes usan el mismo PIN no se distinguen entre sí. No agregues la clave `service_role` a la aplicación. La clave `publishable` es pública; el control de permisos depende de los perfiles y las funciones SQL de `setup.sql`.

## Suspender o reactivar la licencia

El backend Supabase debe permanecer bajo tu propiedad. No entregues al cliente acceso al proyecto Supabase, al repositorio GitHub ni a claves `service_role`; entrégale solo la app y los PIN necesarios.

Desde **SQL Editor**, suspende todas las operaciones de la app con:

```sql
update public.app_license
set enabled = false, updated_at = now()
where id = 1;
```

Para reactivarla, cambia `false` por `true`. El backend deniega las operaciones protegidas inmediatamente; una app abierta vuelve a comprobar la licencia cada 15 segundos. Si el dispositivo está sin conexión, el bloqueo se aplicará cuando vuelva a comunicarse con el servidor.

Un APK no puede hacerse imposible de analizar o copiar: la protección efectiva es mantener los datos y permisos en el servidor y no compartir el control de Supabase. La suspensión bloquea el uso del backend, no borra los datos ya vistos o copiados por el cliente.
