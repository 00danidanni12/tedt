# Configuración segura

1. En Supabase, desactiva el registro público de usuarios en **Authentication → Settings**.
2. Abre **SQL Editor**, pega y ejecuta `setup.sql`.
3. En **Authentication → Users**, crea la cuenta del administrador. Activa la confirmación de correo solo si el usuario podrá confirmarlo.
4. En SQL Editor, asigna el rol de administrador reemplazando el correo:

   ```sql
   insert into public.app_profiles (user_id, role)
   select id, 'admin'
   from auth.users
   where email = 'admin@example.com'
   on conflict (user_id) do update set role = excluded.role;
   ```

5. Crea cada cuenta de trabajador en **Authentication → Users** y asígnale el rol `empleado` con la misma consulta, cambiando el correo y el rol.
6. Inicia sesión con la cuenta de administrador una vez para inicializar los datos. Los siguientes accesos cargarán el estado compartido desde Supabase.

No agregues la clave `service_role` a la aplicación. La clave `publishable` sí es pública; la seguridad depende de las funciones SQL y los roles que instalas con `setup.sql`.
