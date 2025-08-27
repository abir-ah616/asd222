/*
  # Fix Admin Functions and Permissions

  This migration fixes several issues:
  1. Drops and recreates functions with correct return types
  2. Fixes moderator permissions for story parts
  3. Improves audit log readability
  4. Ensures proper RLS policies

  ## Changes Made
  1. Function Fixes
     - Drop and recreate approve_pending_story function
     - Fix function return types
  
  2. Permission Fixes
     - Allow moderators to manage story parts
     - Fix pending story visibility
  
  3. Audit Log Improvements
     - Add helper function for readable audit logs
     - Improve action descriptions
  
  4. RLS Policy Updates
     - Fix moderator access to pending items
     - Ensure proper story part permissions
*/

-- Drop existing functions that have return type issues
DROP FUNCTION IF EXISTS approve_pending_story(uuid, uuid);
DROP FUNCTION IF EXISTS approve_pending_author(uuid, uuid);
DROP FUNCTION IF EXISTS reject_pending_item(text, uuid, text, uuid);

-- Recreate approve_pending_story function with correct return type
CREATE OR REPLACE FUNCTION approve_pending_story(
  p_pending_story_id uuid,
  p_approved_by uuid
) RETURNS void AS $$
DECLARE
  pending_story_record RECORD;
  new_story_id uuid;
  category_record RECORD;
  part_record RECORD;
BEGIN
  -- Get the pending story
  SELECT * INTO pending_story_record
  FROM pending_stories
  WHERE id = p_pending_story_id AND status = 'pending';
  
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pending story not found or already processed';
  END IF;
  
  -- Create the live story
  INSERT INTO stories (
    title, slug, author_id, cover_image, is_featured, published_date
  ) VALUES (
    pending_story_record.title,
    pending_story_record.slug,
    pending_story_record.author_id,
    pending_story_record.cover_image,
    pending_story_record.is_featured,
    now()
  ) RETURNING id INTO new_story_id;
  
  -- Copy categories
  FOR category_record IN 
    SELECT category_id FROM pending_story_categories 
    WHERE pending_story_id = p_pending_story_id
  LOOP
    INSERT INTO story_categories (story_id, category_id)
    VALUES (new_story_id, category_record.category_id);
  END LOOP;
  
  -- Copy story parts
  FOR part_record IN 
    SELECT * FROM pending_story_parts 
    WHERE story_id = p_pending_story_id AND story_type = 'pending'
    ORDER BY part_number
  LOOP
    INSERT INTO story_parts (
      story_id, part_number, title, content, published_date
    ) VALUES (
      new_story_id,
      part_record.part_number,
      part_record.title,
      part_record.content,
      now()
    );
  END LOOP;
  
  -- Update pending story status
  UPDATE pending_stories 
  SET status = 'approved', approved_by = p_approved_by, approved_at = now()
  WHERE id = p_pending_story_id;
  
  -- Log the action
  INSERT INTO audit_logs (
    user_id, user_type, user_email, action, resource_type, resource_id, new_data
  ) VALUES (
    p_approved_by,
    CASE WHEN EXISTS(SELECT 1 FROM admin_users WHERE id = p_approved_by) THEN 'admin' ELSE 'moderator' END,
    (SELECT email FROM auth.users WHERE id = p_approved_by),
    'APPROVE_STORY',
    'story',
    new_story_id,
    jsonb_build_object('title', pending_story_record.title, 'approved_from_pending', p_pending_story_id)
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Recreate approve_pending_author function
CREATE OR REPLACE FUNCTION approve_pending_author(
  p_pending_author_id uuid,
  p_approved_by uuid
) RETURNS void AS $$
DECLARE
  pending_author_record RECORD;
  new_author_id uuid;
BEGIN
  -- Get the pending author
  SELECT * INTO pending_author_record
  FROM pending_authors
  WHERE id = p_pending_author_id AND status = 'pending';
  
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pending author not found or already processed';
  END IF;
  
  -- Create the live author
  INSERT INTO authors (
    username, display_name, bio, avatar, facebook_url, youtube_url, joined_date
  ) VALUES (
    pending_author_record.username,
    pending_author_record.display_name,
    pending_author_record.bio,
    pending_author_record.avatar,
    pending_author_record.facebook_url,
    pending_author_record.youtube_url,
    now()
  ) RETURNING id INTO new_author_id;
  
  -- Update pending author status
  UPDATE pending_authors 
  SET status = 'approved', approved_by = p_approved_by, approved_at = now()
  WHERE id = p_pending_author_id;
  
  -- Log the action
  INSERT INTO audit_logs (
    user_id, user_type, user_email, action, resource_type, resource_id, new_data
  ) VALUES (
    p_approved_by,
    CASE WHEN EXISTS(SELECT 1 FROM admin_users WHERE id = p_approved_by) THEN 'admin' ELSE 'moderator' END,
    (SELECT email FROM auth.users WHERE id = p_approved_by),
    'APPROVE_AUTHOR',
    'author',
    new_author_id,
    jsonb_build_object('display_name', pending_author_record.display_name, 'approved_from_pending', p_pending_author_id)
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Recreate reject_pending_item function
CREATE OR REPLACE FUNCTION reject_pending_item(
  p_table_name text,
  p_item_id uuid,
  p_rejection_reason text,
  p_rejected_by uuid
) RETURNS void AS $$
DECLARE
  sql_query text;
  item_title text;
BEGIN
  -- Validate table name
  IF p_table_name NOT IN ('pending_stories', 'pending_authors', 'pending_story_parts') THEN
    RAISE EXCEPTION 'Invalid table name';
  END IF;
  
  -- Get item title for logging
  IF p_table_name = 'pending_stories' THEN
    SELECT title INTO item_title FROM pending_stories WHERE id = p_item_id;
  ELSIF p_table_name = 'pending_authors' THEN
    SELECT display_name INTO item_title FROM pending_authors WHERE id = p_item_id;
  ELSE
    SELECT title INTO item_title FROM pending_story_parts WHERE id = p_item_id;
  END IF;
  
  -- Update the item status
  sql_query := format('UPDATE %I SET status = $1, rejection_reason = $2, approved_by = $3, approved_at = now() WHERE id = $4', p_table_name);
  EXECUTE sql_query USING 'rejected', p_rejection_reason, p_rejected_by, p_item_id;
  
  -- Log the action
  INSERT INTO audit_logs (
    user_id, user_type, user_email, action, resource_type, resource_id, old_data
  ) VALUES (
    p_rejected_by,
    CASE WHEN EXISTS(SELECT 1 FROM admin_users WHERE id = p_rejected_by) THEN 'admin' ELSE 'moderator' END,
    (SELECT email FROM auth.users WHERE id = p_rejected_by),
    'REJECT_' || upper(replace(p_table_name, 'pending_', '')),
    replace(p_table_name, 'pending_', ''),
    p_item_id,
    jsonb_build_object('title', item_title, 'rejection_reason', p_rejection_reason)
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Function to format audit log actions for better readability
CREATE OR REPLACE FUNCTION format_audit_action(
  action text,
  resource_type text,
  old_data jsonb DEFAULT NULL,
  new_data jsonb DEFAULT NULL
) RETURNS text AS $$
BEGIN
  CASE action
    WHEN 'CREATE_STORY' THEN
      RETURN 'Created story: ' || COALESCE(new_data->>'title', 'Unknown');
    WHEN 'UPDATE_STORY' THEN
      RETURN 'Updated story: ' || COALESCE(new_data->>'title', old_data->>'title', 'Unknown');
    WHEN 'DELETE_STORY' THEN
      RETURN 'Deleted story: ' || COALESCE(old_data->>'title', 'Unknown');
    WHEN 'APPROVE_STORY' THEN
      RETURN 'Approved story: ' || COALESCE(new_data->>'title', 'Unknown');
    WHEN 'REJECT_STORY' THEN
      RETURN 'Rejected story: ' || COALESCE(old_data->>'title', 'Unknown') || ' (Reason: ' || COALESCE(old_data->>'rejection_reason', 'No reason provided') || ')';
    WHEN 'CREATE_AUTHOR' THEN
      RETURN 'Created author: ' || COALESCE(new_data->>'display_name', 'Unknown');
    WHEN 'UPDATE_AUTHOR' THEN
      RETURN 'Updated author: ' || COALESCE(new_data->>'display_name', old_data->>'display_name', 'Unknown');
    WHEN 'DELETE_AUTHOR' THEN
      RETURN 'Deleted author: ' || COALESCE(old_data->>'display_name', 'Unknown');
    WHEN 'APPROVE_AUTHOR' THEN
      RETURN 'Approved author: ' || COALESCE(new_data->>'display_name', 'Unknown');
    WHEN 'REJECT_AUTHOR' THEN
      RETURN 'Rejected author: ' || COALESCE(old_data->>'display_name', 'Unknown') || ' (Reason: ' || COALESCE(old_data->>'rejection_reason', 'No reason provided') || ')';
    WHEN 'CREATE_MODERATOR' THEN
      RETURN 'Created moderator account';
    WHEN 'UPDATE_MODERATOR' THEN
      RETURN 'Updated moderator account';
    WHEN 'TOGGLE_FEATURED_STORY' THEN
      RETURN CASE 
        WHEN new_data->>'is_featured' = 'true' THEN 'Added story to featured: ' || COALESCE(new_data->>'title', 'Unknown')
        ELSE 'Removed story from featured: ' || COALESCE(new_data->>'title', 'Unknown')
      END;
    WHEN 'TOGGLE_FEATURED_AUTHOR' THEN
      RETURN CASE 
        WHEN new_data->>'is_featured' = 'true' THEN 'Added author to featured: ' || COALESCE(new_data->>'display_name', 'Unknown')
        ELSE 'Removed author from featured: ' || COALESCE(new_data->>'display_name', 'Unknown')
      END;
    ELSE
      RETURN action || ' on ' || resource_type;
  END CASE;
END;
$$ LANGUAGE plpgsql;

-- Update RLS policies for better moderator access

-- Allow moderators to see pending stories they created or all if admin
DROP POLICY IF EXISTS "Admins and moderators can manage pending stories" ON pending_stories;
CREATE POLICY "Admins and moderators can manage pending stories"
  ON pending_stories
  FOR ALL
  TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM admin_users WHERE admin_users.id = auth.uid()
    ) OR 
    EXISTS (
      SELECT 1 FROM moderator_users 
      WHERE moderator_users.id = auth.uid() AND moderator_users.is_active = true
    )
  );

-- Allow moderators to manage story parts for stories they have access to
DROP POLICY IF EXISTS "Moderators can manage story parts" ON story_parts;
CREATE POLICY "Moderators can manage story parts"
  ON story_parts
  FOR ALL
  TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM admin_users WHERE admin_users.id = auth.uid()
    ) OR 
    EXISTS (
      SELECT 1 FROM moderator_users 
      WHERE moderator_users.id = auth.uid() AND moderator_users.is_active = true
    )
  );

-- Allow moderators to manage pending story parts
DROP POLICY IF EXISTS "Admins and moderators can manage pending story parts" ON pending_story_parts;
CREATE POLICY "Admins and moderators can manage pending story parts"
  ON pending_story_parts
  FOR ALL
  TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM admin_users WHERE admin_users.id = auth.uid()
    ) OR 
    EXISTS (
      SELECT 1 FROM moderator_users 
      WHERE moderator_users.id = auth.uid() AND moderator_users.is_active = true
    )
  );

-- Function to log admin/moderator actions with better formatting
CREATE OR REPLACE FUNCTION log_admin_action(
  p_action text,
  p_resource_type text,
  p_resource_id uuid DEFAULT NULL,
  p_old_data jsonb DEFAULT NULL,
  p_new_data jsonb DEFAULT NULL
) RETURNS void AS $$
DECLARE
  current_user_id uuid;
  current_user_email text;
  current_user_type text;
BEGIN
  current_user_id := auth.uid();
  
  IF current_user_id IS NULL THEN
    RETURN;
  END IF;
  
  -- Get user email
  SELECT email INTO current_user_email FROM auth.users WHERE id = current_user_id;
  
  -- Determine user type
  IF EXISTS(SELECT 1 FROM admin_users WHERE id = current_user_id) THEN
    current_user_type := 'admin';
  ELSIF EXISTS(SELECT 1 FROM moderator_users WHERE id = current_user_id AND is_active = true) THEN
    current_user_type := 'moderator';
  ELSE
    RETURN; -- Not an admin or moderator
  END IF;
  
  -- Insert audit log
  INSERT INTO audit_logs (
    user_id, user_type, user_email, action, resource_type, resource_id, old_data, new_data
  ) VALUES (
    current_user_id, current_user_type, current_user_email, 
    p_action, p_resource_type, p_resource_id, p_old_data, p_new_data
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Add triggers to automatically log story and author changes
CREATE OR REPLACE FUNCTION trigger_log_story_changes() RETURNS trigger AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM log_admin_action('CREATE_STORY', 'story', NEW.id, NULL, 
      jsonb_build_object('title', NEW.title, 'author_id', NEW.author_id));
    RETURN NEW;
  ELSIF TG_OP = 'UPDATE' THEN
    -- Log featured status changes
    IF OLD.is_featured != NEW.is_featured THEN
      PERFORM log_admin_action('TOGGLE_FEATURED_STORY', 'story', NEW.id, 
        jsonb_build_object('title', OLD.title, 'is_featured', OLD.is_featured),
        jsonb_build_object('title', NEW.title, 'is_featured', NEW.is_featured));
    ELSE
      PERFORM log_admin_action('UPDATE_STORY', 'story', NEW.id,
        jsonb_build_object('title', OLD.title),
        jsonb_build_object('title', NEW.title));
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM log_admin_action('DELETE_STORY', 'story', OLD.id,
      jsonb_build_object('title', OLD.title), NULL);
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION trigger_log_author_changes() RETURNS trigger AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM log_admin_action('CREATE_AUTHOR', 'author', NEW.id, NULL,
      jsonb_build_object('display_name', NEW.display_name, 'username', NEW.username));
    RETURN NEW;
  ELSIF TG_OP = 'UPDATE' THEN
    -- Log featured status changes
    IF OLD.is_featured != NEW.is_featured THEN
      PERFORM log_admin_action('TOGGLE_FEATURED_AUTHOR', 'author', NEW.id,
        jsonb_build_object('display_name', OLD.display_name, 'is_featured', OLD.is_featured),
        jsonb_build_object('display_name', NEW.display_name, 'is_featured', NEW.is_featured));
    ELSE
      PERFORM log_admin_action('UPDATE_AUTHOR', 'author', NEW.id,
        jsonb_build_object('display_name', OLD.display_name),
        jsonb_build_object('display_name', NEW.display_name));
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM log_admin_action('DELETE_AUTHOR', 'author', OLD.id,
      jsonb_build_object('display_name', OLD.display_name), NULL);
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$ LANGUAGE plpgsql;

-- Drop existing triggers if they exist
DROP TRIGGER IF EXISTS log_story_changes ON stories;
DROP TRIGGER IF EXISTS log_author_changes ON authors;

-- Create new triggers
CREATE TRIGGER log_story_changes
  AFTER INSERT OR UPDATE OR DELETE ON stories
  FOR EACH ROW EXECUTE FUNCTION trigger_log_story_changes();

CREATE TRIGGER log_author_changes
  AFTER INSERT OR UPDATE OR DELETE ON authors
  FOR EACH ROW EXECUTE FUNCTION trigger_log_author_changes();

-- Grant necessary permissions
GRANT EXECUTE ON FUNCTION approve_pending_story(uuid, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION approve_pending_author(uuid, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION reject_pending_item(text, uuid, text, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION format_audit_action(text, text, jsonb, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION log_admin_action(text, text, uuid, jsonb, jsonb) TO authenticated;