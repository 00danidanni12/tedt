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
